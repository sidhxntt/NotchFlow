import AppKit
import Carbon.HIToolbox
import Combine
import ServiceManagement
import SwiftUI

/// Owns the notch panels for the lifetime of the app — one per screen the
/// `DisplayPlacement` setting covers, each pinned to its screen's top-center.
/// All panels share one `NotchModel` (one conversation, one Recent list); the
/// model's `activeDisplay` says which screen's island is unfurled, the rest
/// keep their resting notch.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The live panels, keyed by `CGDirectDisplayID` so screen plug/unplug and
    /// layout changes diff cleanly against `NSScreen.screens`.
    private var panels: [CGDirectDisplayID: NotchPanel] = [:]
    /// True while a macOS secure prompt (Touch ID, password, purchase) is on
    /// screen — the panels are ordered out for its duration. See `SecurePromptGuard`.
    private var panelsHiddenForSecurePrompt = false
    /// Opens the island ahead of an incoming file drag (see the type's docs).
    private var fileDragMonitor: FileDragProximityMonitor?
    /// The screen geometry each live panel's tree was built against, so a
    /// screen-parameters notification can tell a real change from a no-op.
    private var panelMetrics: [CGDirectDisplayID: NotchMetrics] = [:]
    /// Pending shrink of a panel's window to its closed island, debounced so the
    /// collapse spring finishes before the window is cut down.
    private var panelShrinks: [CGDirectDisplayID: DispatchWorkItem] = [:]
    /// Shared by the notch and the Settings scene so a preference updates the
    /// running overlay immediately rather than configuring a second app state.
    private(set) lazy var model = NotchModel(ai: AppDelegate.makeService())
    private lazy var capabilities = NotchCapabilityStore.shared
    private lazy var utilityCapabilities = UtilityCapabilityService.shared
    private var capabilityRefreshTask: Task<Void, Never>?
    private var openObserver: AnyCancellable?
    private var licenseObserver: AnyCancellable?
    private var agenticModeObserver: AnyCancellable?
    private var productServicesStarted = false
    /// Set once the shell environment warm-up has been queued, which the CLI
    /// warm-ups depend on; see `warmUpAgenticServicesIfNeeded`.
    private var agenticWarmUpsArmed = false
    private var agenticWarmUpsDone = false
    /// True once the product has run in this process and then been torn down by
    /// a blocked entitlement. Starting it a second time in the same process would
    /// register every observer in `startProductServices` again, so the next
    /// unblock relaunches the app instead (see `applyEntitlement`).
    private var productServicesWereSuspended = false
    private var relaunchInFlight = false
    /// Ticks while running work finishes after a license block (LIC-02).
    private var licenseGraceTimer: Timer?
    /// Retains the explicit Dot Dock artwork. AppKit's default tile can re-read
    /// the bundle icon after an accessory app becomes regular, so Dot owns the
    /// tile content directly; Original removes the view and restores default
    /// Dock rendering.
    private var appIconDockView: NSView?
    /// Dot follows the system's effective light/dark appearance even though the
    /// notch windows themselves deliberately render with a dark appearance.
    private var appIconAppearanceObservation: NSKeyValueObservation?

    /// Pick the live backend for the selected provider when an API key is
    /// available (env var or the stored entry from Settings), otherwise fall
    /// back to the offline stub so the UI still works out of the box.
    private static func makeService() -> AIService {
        let provider = APIKeyStore.selectedProvider
        // Codex is keyless — it authenticates via the user's `codex login`, not an
        // API key — so it bypasses the key guard entirely. If the CLI isn't installed
        // / signed in, the service still builds and surfaces a helpful error on use
        // (and `isConfigured` reports false so the UI prompts setup first).
        if provider == .codex {
            return CodexCLIService(model: APIKeyStore.effectiveModel(for: .codex))
        }
        // Claude Code is the same keyless pattern: the user's own `claude` sign-in,
        // no API key. See `ClaudeCLIService` for the compliance posture.
        if provider == .claudeCode {
            return ClaudeCLIService(model: APIKeyStore.effectiveModel(for: .claudeCode))
        }
        // Grok CLI is the same keyless pattern — the user's own `grok login`
        // (browser OAuth) or `XAI_API_KEY`, no key of ours. See `GrokCLIService`.
        if provider == .grokCode {
            return GrokCLIService(model: APIKeyStore.effectiveModel(for: .grokCode))
        }
        // Command Code is the same keyless pattern — the user's own `cmd login`
        // account, no key of ours. See `CommandCodeCLIService`.
        if provider == .commandCode {
            return CommandCodeCLIService(model: APIKeyStore.effectiveModel(for: .commandCode))
        }
        // pi is the same keyless pattern — whichever providers the user signed pi
        // into with its own `/login`, no key of ours. See `PiCLIService`.
        if provider == .piCode {
            return PiCLIService(model: APIKeyStore.effectiveModel(for: .piCode))
        }
        // A custom endpoint is gated on being *configured* (URL + model), not on a
        // key: a local server authenticates nobody, so an empty key is a normal
        // setup there and the request simply goes out without an auth header.
        if provider == .custom {
            guard CustomProvider.isConfigured else { return StubAIService() }
            return makeService(provider: provider,
                               apiKey: APIKeyStore.keyOrEmpty(for: provider),
                               model: APIKeyStore.effectiveModel(for: provider))
        }
        guard let key = APIKeyStore.current(for: provider) else {
            return StubAIService()
        }
        let model = APIKeyStore.effectiveModel(for: provider)
        return makeService(provider: provider, apiKey: key, model: model)
    }

    /// Build the concrete client for `provider` at an explicit `model` (nil ⇒ the
    /// provider default). Factored out of `makeService()` so the light-task router
    /// (XII-132) can build a second service pinned to the provider's light model
    /// without duplicating the Anthropic-vs-OpenAI client selection. Same protocol
    /// split as the main path — nothing else about a request changes.
    static func makeService(provider: Provider, apiKey: String, model: String?) -> AIService {
        // Codex is a subprocess backend, not HTTP — route it before the client split
        // (the `apiKey` is ignored; it authenticates via `codex login`). Defensive:
        // the no-arg `makeService` already special-cases it, but any other caller
        // (regenerate-with-model) lands here too.
        if provider == .codex {
            return CodexCLIService(model: model)
        }
        if provider == .claudeCode {
            return ClaudeCLIService(model: model)
        }
        if provider == .grokCode {
            return GrokCLIService(model: model)
        }
        if provider == .commandCode {
            return CommandCodeCLIService(model: model)
        }
        if provider == .piCode {
            return PiCLIService(model: model)
        }
        if provider.isOpenAICompatible {
            return OpenAICompatAIService(provider: provider, apiKey: apiKey, model: model)
        } else {
            return AnthropicAIService(provider: provider, apiKey: apiKey, model: model)
        }
    }

    /// True when a real key is available for the selected provider — i.e. the
    /// backend `makeService` builds is live rather than the offline stub. Drives
    /// the result view's "set up your model" prompt when false.
    private static func isConfigured() -> Bool {
        let provider = APIKeyStore.selectedProvider
        // Codex / Claude Code are "configured" when the CLI is installed and signed
        // in, not when a key is stored (they have none).
        if provider == .codex { return CodexCLIService.isAvailable }
        if provider == .claudeCode { return ClaudeCLIService.isAvailable }
        if provider == .grokCode { return GrokCLIService.isAvailable }
        if provider == .commandCode { return CommandCodeCLIService.isAvailable }
        if provider == .piCode { return PiCLIService.isAvailable }
        // The custom endpoint is "configured" when it has a URL and a model id —
        // its key is optional (see `CustomProvider`).
        if provider == .custom { return CustomProvider.isConfigured }
        return APIKeyStore.current(for: provider) != nil
    }

    /// Point the model at the right backend AND tell it whether that backend is
    /// live, so both move together. Called at launch and whenever Settings saves a
    /// key / switches providers.
    private func syncService() {
        guard productServicesStarted else { return }
        model.setService(AppDelegate.makeService())
        model.isConfigured = AppDelegate.isConfigured()
    }
    /// The menu bar item and its menu — the app's one always-visible handle
    /// besides the notch. Held for the app's lifetime; `nil` is never the state
    /// (hiding the icon tears down the status item inside the controller, not
    /// the controller itself).
    private var menuBar: MenuBarController?
    /// Local key monitor backing ⌘, → Settings. App-scoped (not a global Carbon
    /// hot key), so ⌘, only opens Settings while Notch is frontmost and stays out
    /// of every other app's way. Held so it lives for the app's lifetime.
    private var settingsHotKeyMonitor: Any?
    /// The user-configurable global shortcut that toggles the panel open/closed.
    /// The default is a double-tap of ⌥ (held by `summonDoubleTap`); a recorded
    /// chord uses `summonHotKey` instead. Exactly one is live at a time. Both are
    /// held strongly so they stay registered and rebuilt whenever the Settings →
    /// General recorder changes the config; both `nil` while disabled.
    private var summonHotKey: HotKey?
    private var summonDoubleTap: DoubleTapModifierMonitor?
    /// Every complete user-authored `[shortcut, prompt]` binding. The closure for
    /// each registration captures only its stable id and reads the current prompt
    /// at fire time, so editing prompt text needs no hot-key churn.
    private var promptHotKeys: [UUID: HotKey] = [:]
    /// Modifier-only prompt bindings use the same clean double-tap recognizer as
    /// summon; Carbon hot keys cannot represent a bare modifier.
    private var promptDoubleTaps: [UUID: DoubleTapModifierMonitor] = [:]
    /// Experimental Force Touch entry into the same selected-text composer. It
    /// reads the user's pressure level live on every press.
    private var selectedTextForceClick: ForceClickMonitor?

    /// True while a prompt shortcut's selection capture is still in flight — the
    /// web-content path can wait a few hundred ms for a browser to build its
    /// accessibility tree, and a chord repeated inside that window must be ignored
    /// rather than start a second round.
    private var isCapturingSelection = false

    /// The selected-text shortcut found Accessibility missing and already took
    /// the user to its privacy pane once this launch.
    private var accessibilityPaneShownThisLaunch = false

    /// Whether `app` has an ordinary window on the Space the user is looking at.
    /// The window list carries owner and layer without Screen Recording access.
    private static func hasWindowOnCurrentSpace(_ app: NSRunningApplication) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return true }
        return windows.contains { window in
            (window[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier
                && (window[kCGWindowLayer as String] as? Int) == 0
        }
    }

    /// Mouse monitors behind `updatePanelPointerGate`.
    private var panelPointerMonitors: [Any] = []

    /// The app that was frontmost right before the panel opened. The open path
    /// activates Notch (see the `$open` observer) so accessibility-based input
    /// tools can reach the prompt field; this is who gets activation back when
    /// the panel closes, so the user lands exactly where they were.
    private var appToRestoreOnClose: NSRunningApplication?

    /// The panel is wider/taller than the resting notch so the glass has room to
    /// unfurl downward. The SwiftUI view draws the notch at the top-center of
    /// this canvas; the empty area around it is fully transparent and
    /// click-through (see `ContentView`'s hit testing).
    private let canvasWidth: CGFloat = 760
    private let canvasHeight: CGFloat = 640

    /// Resolve a duplicate-instance launch: the NEWEST instance survives (in the
    /// reinstall flow that's the freshly installed build; in the Xcode dev loop
    /// it's the copy you just ran) and every older duplicate is told to quit.
    /// Returns true when a newer instance exists — the caller (this launch)
    /// should bow out. The ordering is strict (launch date, pid as tiebreak) so
    /// two instances racing through this guard can never both conclude "I win"
    /// — or both quit.
    private func resignedToNewerInstance() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let me = NSRunningApplication.current
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != me.processIdentifier }
        guard !others.isEmpty else { return false }

        // Strict total order: older launch date loses; identical/unknown dates
        // fall back to pid (monotonic enough for two copies spawned seconds apart).
        func loses(_ a: NSRunningApplication, to b: NSRunningApplication) -> Bool {
            if let la = a.launchDate, let lb = b.launchDate, la != lb { return la < lb }
            return a.processIdentifier < b.processIdentifier
        }

        if others.allSatisfy({ loses($0, to: me) }) {
            // This launch is the newest claim — sweep the stale copies out.
            others.forEach { $0.terminate() }
            return false
        }
        return true   // an even newer instance exists; it runs the same sweep
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard — must run before anything else builds state.
        // Duplicate instances are real here: the relaunch in
        // `scripts/reinstall.sh` races LaunchServices (an `open` that reported
        // -600 can still land its queued launch after the direct-spawn fallback
        // already fired), and overlapping reinstall passes interleave their
        // pkill→open sequences. LaunchServices only dedups launches that go
        // through it — a directly-spawned binary bypasses that — and nothing
        // in-app stopped a second copy, so once doubled the app stayed doubled.
        if resignedToNewerInstance() {
            NSApp.terminate(nil)
            return
        }

        // Clear what an interrupted in-app update left beside this app: hidden
        // staging folders and backups. File work only, so off the main thread.
        let runningBundle = Bundle.main.bundleURL
        Task.detached(priority: .utility) {
            UpdateInstallPlanner.sweepLeftovers(besideRunningBundle: runningBundle)
        }

        APIKeyStore.migrateLegacyKeys()
        // This is deliberately outside the entitlement boundary. The menu is
        // the one always-visible route back to Buy / Activate when product
        // services are unavailable, so it must exist while the state is still
        // checking and after a trial expires.
        installMenuBar()

        // Settings are a real macOS Settings scene. Keep the notch out of the
        // transition: opening preferences must never replace a conversation or
        // expand the island just to configure the app. Registered here, outside
        // the entitlement boundary, because restricted Settings → About is the
        // only route to Buy and Activate: a launch that is blocked from the start
        // never runs `startProductServices`, and the menu's Buy and Activate
        // items post this notification. `SettingsWindowController` itself narrows
        // the window to About while the license is blocked.
        NotificationCenter.default.addObserver(
            forName: .openSettingsRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                SettingsWindowController.shared.present(model: self.model)
            }
        }

        // The trial's expiry timer is a sleeping task; re-read the trial clock
        // on wake so a trial that ran out while the lid was shut is blocked
        // before the first request after wake.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { LicenseService.shared.reevaluateTrial() }
        }

        let license = LicenseService.shared
        licenseObserver = license.$committedState
            .removeDuplicates()
            .sink { [weak self] state in
                self?.applyEntitlement(state, service: license)
            }
        Task {
            await license.resolveInitialState()
        }
    }

    /// Opening NotchFlow again while it runs (double-clicking it in Finder,
    /// Spotlight, Launchpad, or the Dock icon with no window open) brings up
    /// Settings. An accessory app otherwise ignores the reopen, and that left no
    /// way back in for someone who had cleared the summon shortcut and hidden
    /// both icons, or whose notch sits on a closed lid (SET-02). Settings is
    /// already narrowed to About while the licence is blocked. `flag` is not
    /// consulted: the notch panels are always "visible windows", so it would
    /// never be false.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Before product services start, `model` must not be built here; the
        // menu bar's own Settings route is used instead.
        if productServicesStarted {
            SettingsWindowController.shared.present(model: model)
        } else {
            NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
        }
        return false
    }

    /// Product construction is intentionally below the entitlement boundary.
    /// While the license is checking or blocked, no notch, agent bridge, global
    /// shortcut, updater, utility poller, or AI service is started.
    private func startProductServices() {
        guard !productServicesStarted else { return }
        productServicesStarted = true
        model.resumeAfterEntitlementRestored()

        if agenticModeObserver == nil {
            agenticModeObserver = capabilities.$agenticModeEnabled
                .removeDuplicates()
                .sink { [weak self] enabled in
                    self?.applyAgenticMode(enabled)
                }
        }
        applyAgenticMode(capabilities.agenticModeEnabled)

        // Step aside for Touch ID / password / purchase prompts: the notch's
        // canvas sits over the top of the screen and must not be on screen while
        // the system is asking the user to authenticate.
        SecurePromptGuard.shared.start { [weak self] visible in
            self?.setPanelsHiddenForSecurePrompt(visible)
        }

        startFileDragMonitor()
        // Staged drops whose delayed removal a quit cut short (TRY-10).
        capabilities.sweepStagedFiles()

        // Agent app by default: no Dock icon, no app menu — it's a pure overlay.
        // The user can opt into a Dock icon (Settings → General), which flips this
        // to `.regular`; `applyDockIconVisibility` reads the persisted choice.
        applyDockIconVisibility()

        // Restore the chosen artwork only after the activation policy has created
        // the app's Dock identity. Applying it before `.regular` can be overwritten
        // when AppKit installs the bundle's primary icon into the new Dock tile.
        applyAppIconStyle()

        // …and the menu bar item, the counterpart handle: with no Dock icon the
        // status menu is the only way in that doesn't require remembering the
        // summon shortcut or reaching the notch (full-screen Spaces cover it).
        installMenuBar()

        // Before anything reads the Force Click rung: an unset key now means off
        // (see `ForceClickPressure.current`), so an existing install has its old
        // implicit `.medium` written down here, once, rather than being disarmed
        // by the changed default.
        ForceClickPressure.seedDefaultForExistingInstalls()

        // Seed the configured flag to match the service the model launched with.
        model.isConfigured = AppDelegate.isConfigured()

        // …and re-seed it once a CLI's binary resolution lands. For the five CLI
        // providers "configured" IS "the binary resolved and you're signed in",
        // and that answer is resolved asynchronously (`warmUp()` below) — a read
        // taken here, on a cold cache, is always `false`. Without this observer
        // that `false` latched for the whole session: with `codex` / `claude` /
        // `grok` / `cmd` / `pi` as the selected provider, every launch came up claiming
        // nothing was configured — the Ask chip red on "Choose model…", the model
        // list falling back to the CLI offer — until some Settings action posted
        // `.aiBackendChanged`. Registered *before* the warm-ups so the probe
        // can't finish into a window where nobody is listening.
        NotificationCenter.default.addObserver(
            forName: .cliAvailabilityResolved, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let now = AppDelegate.isConfigured()
                guard now != self.model.isConfigured else { return }
                // Only the flag moves: a CLI provider's service is built keyless
                // (`makeService` never returns the stub for one), so the backend
                // was already the right object — it was the *claim* about it that
                // was stale.
                self.model.isConfigured = now
            }
        }

        // Start sampling mouse movement so a hover-open can read the cursor's
        // approach vector — the entry physics in `NotchIsland` feed on it.
        MouseVelocityTracker.shared.start()

        // Read the user's shell PATH first — every CLI lookup below needs it, and
        // it costs an interactive login shell, so it must not land on the main
        // thread mid-render.
        ShellEnvironment.warmUp()
        // Resolve the `codex` / `claude` / `grok` / `pi` binaries off-main now, so
        // the first time Settings asks `isAvailable` (a SwiftUI render) it reads a
        // warm cache instead of paying the smoke-test spawn on the main thread.
        // Command Code is not among them any more — it is retired, so `cmd` is never
        // spawned at all (see `CommandCodeCLIService.isRetired`). Only in Agentic
        // mode: Generic mode spawns no AI tool and fetches no model list (SET-03);
        // turning Agentic mode on later runs the same warm-ups then.
        agenticWarmUpsArmed = true
        warmUpAgenticServicesIfNeeded()
        // Same reason: resolving the proxy may spawn a login shell, and the first
        // agent run must not wait on it.
        ProxyConfig.warmUp()
        // The system's own notification banners feed the resting notch's alert
        // ears with one app's unread count. The watcher is inert without
        // Accessibility and never prompts for it — same standing rule as the
        // clipboard reads in `HotKey`.
        startAlertBannerWatch()
        // Clipboard history captures from its init when the saved switch is on;
        // build it now so a relaunch records copies before the card is opened.
        _ = ClipboardHistoryService.shared
        capabilityRefreshTask = Task { [capabilities] in
            while !Task.isCancelled {
                await capabilities.refresh()
                // Rides the existing one-second beat rather than adding a timer:
                // `sweep` catches banners on a macOS where the Accessibility
                // observer stays quiet (and is the only thing that notices a
                // banner LEAVING), `tick` expires burst slots and stale tallies.
                AlertBannerWatcher.shared.sweep()
                AlertFeedStore.shared.tick(now: Date())
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // Read Calendar at launch if access was already granted, so the workspace
        // can populate its event capability — but never ask here (UTL-04): the
        // prompt waits for the Utilities pane, where the calendar is used. Camera
        // stays user-initiated the same way: macOS displays that prompt only when
        // the user turns on the webcam surface.
        Task { [utilityCapabilities] in
            await utilityCapabilities.refreshCalendar()
        }

        // Warm the ask/note intent engine off the main thread: fetch/load the
        // embedding model and restore (or fit, first run ~seconds) the per-language
        // classification heads, so the first keystroke classifies in ~10ms instead
        // of paying that cost mid-typing. Background priority — typing that lands
        // before this finishes just reads as unsure → ask default.
        Task.detached(priority: .background) {
            await IntentEngine.shared.prepare()
        }

        // Quiet daily update check, deferred past launch so it never competes
        // with first paint. Result only ever surfaces as the gear dot.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            UpdaterService.shared.checkIfDue()
            // Touch the What's New service so it resolves the "unseen version"
            // cue (and records the first-launch baseline) off the launch path.
            // Notes are bundled into the app — there's nothing to fetch.
            _ = WhatsNewService.shared
        }

        model.onIslandFrameChange = { [weak self] id, island in
            self?.fitPanel(id, island: island)
            // The island can grow under a parked pointer (a keyboard summon,
            // an approval card), so the mouse gate follows the shape too.
            self?.updatePanelPointerGate()
        }
        rebuildPanels()
        startPanelPointerGate()

        // The one and only first run: the screen goes black, the mark becomes a
        // real 3D object, spins once and flies into the notch — and the panel
        // opens on the chat prompt where it lands (see `IntroAnimation`). Deferred
        // a beat so the panels have settled into place first; the intro then owns
        // the screen until it hands back.
        if OnboardingService.shared.showIntro, let screen = preferredScreen() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                // Not over a presentation or a full-screen app: the intro stays
                // pending and plays on a later launch instead.
                guard !IntroAnimation.shouldDefer(on: screen) else { return }
                NSApp.activate(ignoringOtherApps: true)
                IntroAnimation.shared.play(on: screen, veiled: { [weak self] in
                    // Once the veil is opaque the resting island is invisible
                    // anyway — take it off the screen for the rest of the intro.
                    // Left up, it is the only key-capable window we own while a
                    // full-screen `.screenSaver` overlay is in front, so AppKit
                    // records it as the app's key window on activation while the
                    // window server refuses to grant it. That wedged pair
                    // (`NSApp.keyWindow === panel` but `isKeyWindow == false`)
                    // makes every later `makeKey` a silent no-op, and the prompt
                    // opens unfocused. Ordered out, it can't be picked — so the
                    // `makeKeyAndOrderFront` that brings it back at the end of the
                    // intro is a first request, and it lands.
                    guard let self, let id = screen.displayID else { return }
                    self.panels[id]?.orderOut(nil)
                }) {
                    OnboardingService.shared.markIntroDone()
                    withAnimation(.spring(response: 0.46, dampingFraction: 0.78)) {
                        self.model.mode = .idle
                        self.model.openPanel(on: screen.displayID)
                    }
                    self.presentPermissionBriefingIfNeeded()
                }
            }
        }

        // When the panel opens (on hover), make the active screen's panel the
        // key window so keystrokes land in the prompt field immediately — no
        // extra click needed — and ALSO activate the app itself. Key status
        // alone routes physical keystrokes and Apple's own dictation (both ride
        // the in-process text-input context), but third-party voice/dictation
        // tools (Typeless & co.) locate the field to fill via the Accessibility
        // API's *focused application*, which follows app activation — while we
        // stay inactive they see no focused field, or type into the app behind
        // us. Activation is what makes the prompt reachable to them; the app
        // that was frontmost is recorded and re-activated on close so focus
        // returns where the user was. (With the default `.accessory` policy the
        // menu bar stays with the front app even while we're active.) Keyed on
        // (open, activeDisplay) together so a display *switch* while open hands
        // the keyboard over with the island.
        openObserver = model.$open
            .combineLatest(model.$activeDisplay, model.$keyboardDeferredForApproval)
            .removeDuplicates(by: ==)
            .sink { [weak self] isOpen, active, keyboardDeferred in
                guard let self else { return }
                if isOpen && keyboardDeferred {
                    // An approval opened the panel while the user may be typing
                    // elsewhere: uncover the canvas so the card draws, but take
                    // neither the keyboard nor the outside selection. This runs
                    // again with `keyboardDeferred` false once the pointer moves
                    // onto the panel, and the branch below hands the keyboard over.
                    for (id, panel) in self.panels where self.model.isOpen(on: id) {
                        self.panelShrinks[id]?.cancel()
                        panel.setVisibleHeight(self.canvasHeight)
                    }
                    return
                }
                if isOpen {
                    // Uncover the whole canvas before the open spring's first
                    // frame, so nothing it draws lands outside the window.
                    for (id, panel) in self.panels where self.model.isOpen(on: id) {
                        self.panelShrinks[id]?.cancel()
                        panel.setVisibleHeight(self.canvasHeight)
                    }
                    // Read the outside selection HERE, on the synchronous open
                    // edge — before the activation below makes NotchFlow's own
                    // prompt the focused element and the app that owned the
                    // selection stops being frontmost.
                    self.carryInOutsideSelection()
                    // This fires synchronously inside the hover handler ($open
                    // publishes on willSet) — BEFORE SwiftUI commits the open
                    // animation's first frame. The key-window dance does
                    // window-server round trips, so running it inline taxes
                    // that exact frame. Defer one runloop turn: the spring's
                    // first frame renders first, the keyboard handoff lands
                    // right after (still well ahead of NotchBody raising
                    // focus at +0.08s).
                    DispatchQueue.main.async {
                        guard self.model.open else { return }
                        // Debug paths set `open` without claiming a display; fall
                        // back to the preferred screen's panel so they still key.
                        let target = active.flatMap { self.panels[$0] }
                            ?? self.preferredScreen()?.displayID.flatMap { self.panels[$0] }
                            ?? self.panels.values.first
                        for p in self.panels.values where p !== target && p.isKeyWindow {
                            p.resignKey()
                        }
                        target?.makeKeyAndOrderFront(nil)
                        // Record who was frontmost, then bring Notch forward so
                        // AX-based input tools can see the focused prompt field.
                        // A display switch while already open re-runs this block
                        // with Notch itself frontmost — the guard keeps the
                        // original app on record instead of overwriting it.
                        if let front = NSWorkspace.shared.frontmostApplication,
                           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                            self.appToRestoreOnClose = front
                        }
                        NSApp.activate(ignoringOtherApps: true)
                        // Long-running agent: piggyback the daily update check on
                        // panel opens so it still happens without relaunches.
                        UpdaterService.shared.checkIfDue()
                    }
                } else {
                    for p in self.panels.values {
                        if p.isKeyWindow { p.resignKey() }
                        // Closing mid-composition can skip the field's end-editing
                        // notification, which would strand the panel at its lowered
                        // (editing) level. Force every panel back to resting on close.
                        p.restRestingLevel()
                    }
                    // Hand activation back to the app the user came from (recorded
                    // at open). Skipped when we're no longer active — the user
                    // already switched into another app themselves, and re-activating
                    // the recorded one would fight that choice. ALSO skipped while the
                    // standalone History window is open: yielding activation would push
                    // this whole `.accessory` app to the background and drag that
                    // window down with it (it would look like it closed itself). The
                    // History window is independent of the notch panel — folding the
                    // notch must not disturb it.
                    //
                    // The recorded app is skipped when it was hidden meanwhile
                    // (activating would unhide it) or has no window on the Space
                    // the user is on now (activating would switch Spaces). Then
                    // NotchFlow just steps back and macOS picks the frontmost
                    // window here (INP-06).
                    if NSApp.isActive,
                       !HistoryArchiveWindowController.shared.isVisible {
                        if let prev = self.appToRestoreOnClose, !prev.isTerminated,
                           !prev.isHidden, Self.hasWindowOnCurrentSpace(prev) {
                            NSApp.yieldActivation(to: prev)
                            prev.activate()
                        } else if self.appToRestoreOnClose != nil {
                            NSApp.deactivate()
                        }
                    }
                    self.appToRestoreOnClose = nil
                }
            }

        // Debug aid: NOTCH_OPEN=1 opens the panel at launch (and optionally seeds
        // a result via NOTCH_DEMO=1) so the expanded glass can be inspected
        // without a live hover. No effect in normal use.
        let env = ProcessInfo.processInfo.environment
        if env["NOTCH_OPEN"] == "1" {
            model.openPanel(on: preferredScreen()?.displayID)
            if env["NOTCH_DEMO"] == "1" {
                // NOTCH_DEMO_TEXT lets us seed arbitrary markdown for inspecting
                // the answer renderer; falls back to the original one-liner.
                // NOTCH_DEMO_SOURCES="host.com,other.com" decorates the answer
                // with citation chips; NOTCH_DEMO_USED_CLIP=1 marks the question
                // clipboard-enriched. Both for screenshotting those real states.
                let sources: [WebSource] = (env["NOTCH_DEMO_SOURCES"] ?? "")
                    .split(separator: ",")
                    .map { WebSource(title: String($0), url: "https://\(String($0))", date: nil) }
                model.seedDemo(
                    question: env["NOTCH_DEMO_Q"] ?? "Explain liquid glass in one line",
                    answer: env["NOTCH_DEMO_TEXT"]
                        ?? "A material language built on translucency, refraction and flow — light passes **through** it, not just over it.",
                    sources: sources,
                    usedClipboard: env["NOTCH_DEMO_USED_CLIP"] == "1"
                )
            }
            // NOTCH_DEMO_INPUT=<line> types into the idle input (inline routing
            // hint shows; NOTCH_DEMO_INPUT_ROUTE=ask|note|remind pins the verb
            // via the Tab override); NOTCH_DEMO_SAVED=notes|reminders holds the
            // "Added to …" capture cue on screen. Screenshot aids only.
            if let line = env["NOTCH_DEMO_INPUT"], !line.isEmpty {
                let route: NotchModel.Panel?
                switch env["NOTCH_DEMO_INPUT_ROUTE"] {
                case "note":   route = .note
                case "remind": route = .reminder
                case "ask":    route = .chat
                default:       route = nil
                }
                model.seedDemoInput(line, route: route)
            }
            switch env["NOTCH_DEMO_SAVED"] {
            case "notes":     model.seedDemoSaved(toReminders: false)
            case "reminders": model.seedDemoSaved(toReminders: true)
            default: break
            }
            // NOTCH_DEMO_THREAD=1 seeds a long multi-turn conversation so the
            // scrolling/edge-fade of the result view can be inspected at launch
            // without any clicking. Debug aid only.
            if env["NOTCH_DEMO_THREAD"] == "1" {
                model.seedDemoThread()
            }
            // NOTCH_DEMO_HISTORY=1 expands the recent list at launch so the idle
            // panel (RECENT header + Clear pill) can be inspected without a hover.
            if env["NOTCH_DEMO_HISTORY"] == "1" {
                model.showHistory = true
            }
            #if DEBUG
            // TEMP: NOTCH_DEMO_AGENT=N seeds N settled agent cards + opens history.
            if let n = env["NOTCH_DEMO_AGENT"].flatMap({ Int($0) }), n > 0 {
                AgentTaskManager.shared._debugSeedSettled(n)
                model.showHistory = true
            }
            // NOTCH_DEMO_AGENT_COMPOSE=1 arms the agent compose (folder + engine
            // chips unfurl; the input hint reads the engine) so the compose
            // surface can be screenshotted. NOTCH_DEMO_AGENT_FOLDER names the
            // project the folder chip shows. Combine with NOTCH_DEMO_INPUT for
            // a typed task line. Screenshot aid only.
            if env["NOTCH_DEMO_AGENT_COMPOSE"] == "1" {
                model.enterAgentCompose()
                // Set the demo folder directly on the transient compose state —
                // passing it through enterAgentCompose(folder:) would persist it
                // as the real "last project" memory.
                if let path = env["NOTCH_DEMO_AGENT_FOLDER"] {
                    model.agentComposeFolder = URL(fileURLWithPath: path)
                }
                // NOTCH_DEMO_AGENT_PICKER=1 additionally opens the model+effort
                // quick picker card off the compose chip (the ⌘⇧I card), so the
                // popover itself can be screenshotted. Screenshot aid only.
                if env["NOTCH_DEMO_AGENT_PICKER"] == "1" {
                    model.showAgentPicker = true
                }
            }
            #endif
        }
        #if DEBUG
        // NOTCH_DEMO_UPDATE=<version> pins the updater to "a build is waiting", so
        // the "Update to X" chips (idle bucket row + recent manage bar) can be
        // posed without a real newer release. Screenshot aid only.
        if let v = env["NOTCH_DEMO_UPDATE"], !v.isEmpty {
            UpdaterService.shared._debugPinAvailable(v)
        }
        // NOTCH_DEMO_AGENT_RUN=<activity line> seeds one RUNNING agent card
        // (prompt via NOTCH_DEMO_AGENT_PROMPT, elapsed seconds via
        // NOTCH_DEMO_AGENT_ELAPSED, default 3m40s). With NOTCH_OPEN=1 the row
        // shows inside the expanded Recent list; without it, the resting notch
        // plays its busy ears (live verb + clock). Screenshot aid only.
        if let activity = env["NOTCH_DEMO_AGENT_RUN"], !activity.isEmpty {
            let elapsed = env["NOTCH_DEMO_AGENT_ELAPSED"].flatMap(Double.init) ?? 220
            AgentTaskManager.shared._debugSeedRunning(
                prompt: env["NOTCH_DEMO_AGENT_PROMPT"] ?? "Demo agent task",
                activity: activity,
                elapsed: elapsed,
                // NOTCH_DEMO_AGENT_LOG=<n> fills the run's work trail with n
                // seeded entries, so the live detail page can be exercised at
                // realistic (hundreds-of-rows) size.
                logLines: env["NOTCH_DEMO_AGENT_LOG"].flatMap(Int.init) ?? 0
            )
            if env["NOTCH_OPEN"] == "1" { model.showHistory = true }
        }
        // NOTCH_DEMO_FORCE=menu|answer poses the force-click box beside a point
        // on screen, so the real surface can be shot without a trackpad press.
        // `menu` opens the composer over NOTCH_DEMO_FORCE_TEXT with the rows in
        // NOTCH_DEMO_FORCE_ROWS ("A|B|C"); `answer` opens the finished card for
        // NOTCH_DEMO_FORCE_Q / NOTCH_DEMO_FORCE_A. NOTCH_DEMO_FORCE_AT="x,y" is
        // in screenshot coordinates (top-left origin). Screenshot aid only.
        if let pose = env["NOTCH_DEMO_FORCE"], !pose.isEmpty {
            let screen = NSScreen.main?.frame ?? .zero
            let at = (env["NOTCH_DEMO_FORCE_AT"] ?? "")
                .split(separator: ",").compactMap { Double($0) }
            let point = at.count == 2
                ? NSPoint(x: screen.minX + at[0], y: screen.maxY - at[1])
                : NSPoint(x: screen.midX, y: screen.midY)
            let text = env["NOTCH_DEMO_FORCE_TEXT"]
                ?? "Der Termin wurde auf Donnerstag verschoben."
            if pose == "menu" {
                let rows = env["NOTCH_DEMO_FORCE_ROWS"]
                    ?? "Translate → En|Proofread|Summarize in three lines"
                // Demo rows are process-local. Persisting them used to overwrite
                // the user's actual Prompt shortcuts with `prompt: "Demo"` and
                // leave that damage behind after the screenshot run ended.
                PromptShortcutStore.debugOverride = rows.split(separator: "|").map {
                    PromptShortcut(prompt: "Demo", name: String($0),
                                   showsInForceTouch: true)
                }
            }
            // The answer half of the pose, on its own so `menu` can hand over to
            // it later through the very same controller — which is the real
            // "the box becomes the answer" morph, not a second window.
            let showAnswer = { [weak self] in
                guard let self else { return }
                let id = self.model.seedDemoDetachedThread(
                    question: env["NOTCH_DEMO_FORCE_Q"] ?? text,
                    answer: pose == "thinking" ? ""
                        : (env["NOTCH_DEMO_FORCE_A"]
                            ?? "The meeting was moved to Thursday."))
                DetachedSessionWindowController.presentCompactShortcut(
                    shortcutID: SelectedTextShortcutStore.actionID, threadID: id,
                    title: L("shortcuts.promptAction.window.context"),
                    model: self.model, near: point, sourceApplication: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                if pose == "answer" || pose == "thinking" { return showAnswer() }
                DetachedSessionWindowController.presentCompactShortcutComposer(
                    shortcutID: SelectedTextShortcutStore.actionID,
                    selectedText: text, model: self.model, near: point,
                    sourceApplication: nil, forceTouch: true)
                // NOTCH_DEMO_FORCE_THEN=<seconds> runs the shortcut for us that
                // many seconds later, so a screen recording catches the whole
                // gesture — box, hand-off, answer — in one take.
                if let after = env["NOTCH_DEMO_FORCE_THEN"].flatMap(Double.init) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + after,
                                                  execute: showAnswer)
                }
            }
        }
        #endif
        #if DEBUG
        // Debug aid: render Settings → Stats to a PNG and quit, so the pane can be
        // looked at without waking the machine or driving the pointer. No-op
        // unless NOTCH_STATS_SNAPSHOT names a file.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            StatsSnapshot.renderIfRequested(history: self.model.history)
        }
        #endif




        // Debug aid: NOTCH_SETTINGS=1 opens the standalone Settings window at
        // launch. Passing a category's raw name instead (NOTCH_SETTINGS=Stats)
        // selects that pane before the window appears. No effect in normal use.
        if let settings = env["NOTCH_SETTINGS"], !settings.isEmpty {
            let target = InlineSettingsView.Section(rawValue: settings)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                if let target { self.model.settingsSection = target.rawValue }
                NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
            }
        }
        // Re-diff the panels when the screen layout changes (display added or
        // removed, resolution change, notebook lid open/close, etc.).
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // The Settings → Display placement choice creates/destroys panels live.
        NotificationCenter.default.addObserver(
            forName: .displayPlacementChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildPanels()
            }
        }

        // The Settings → General Dock-icon choice flips the activation policy live.
        NotificationCenter.default.addObserver(
            forName: .dockIconVisibilityChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.applyDockIconVisibility()
            }
        }

        if AppIconStyleFeature.isEnabled {
            // The Settings → Appearance icon cards replace the live Dock / app-
            // switcher artwork. This is independent of whether the Dock icon is
            // currently visible; a later show still uses the stored choice.
            NotificationCenter.default.addObserver(
                forName: .appIconStyleChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.applyAppIconStyle()
                }
            }
            appIconAppearanceObservation = NSApp.observe(
                \.effectiveAppearance,
                options: [.new]
            ) { [weak self] _, _ in
                Task { @MainActor in
                    guard AppIconStyle.current == .dot else { return }
                    self?.applyAppIconStyle()
                    NotificationCenter.default.post(
                        name: .appIconAppearanceChanged,
                        object: nil)
                }
            }
        }

        // The Settings → General menu-bar-icon choice adds/removes the status
        // item live.
        NotificationCenter.default.addObserver(
            forName: .menuBarIconVisibilityChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.menuBar?.apply()
            }
        }

        // When the user saves an API key or switches providers in Settings,
        // rebuild the AI service so the next question goes live immediately — no
        // restart needed.
        NotificationCenter.default.addObserver(
            forName: .aiBackendChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.syncService()
            }
        }

        // The app menu's "Check for Updates…" command (see `NotchFlowApp`'s
        // `.commands`) routes here: open Settings → About and start a manual check.
        NotificationCenter.default.addObserver(
            forName: .checkForUpdatesRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.checkForUpdatesFromMenu()
            }
        }

        // The Recent list's "See all" action opens the standalone History window
        // showing the complete, uncapped archive (the notch keeps only the newest
        // slice). A real top-level window, managed by its own controller.
        NotificationCenter.default.addObserver(
            forName: .openHistoryArchiveRequested,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in
                guard let self else { return }
                let scope = (notification.userInfo?["scope"] as? String)
                    .flatMap(HistoryArchiveScope.init(rawValue:)) ?? .all
                HistoryArchiveWindowController.shared.present(
                    model: self.model,
                    scope: scope
                )
            }
        }

        // Wire the answer-ready notification service: set its delegate so taps
        // route back here, and observe the tap so we can summon the panel and
        // reopen the conversation. (The banners themselves are posted from
        // `NotchModel.submit` when a round finishes after the user walked away.)
        NotificationService.shared.configure()
        NotificationCenter.default.addObserver(
            forName: NotificationService.answerTapped,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self else { return }
                guard self.productServicesStarted else {
                    self.presentRestrictedSettings()
                    return
                }
                guard let id = note.userInfo?[NotificationService.threadIDKey] as? UUID
                else { return }
                // Bring the app forward so the summoned panel is interactive even
                // when Notch wasn't frontmost, then open on the screen under the
                // mouse and route straight to that thread's detail view.
                NSApp.activate(ignoringOtherApps: true)
                let display = self.displayForSummon()
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                    if !self.model.open {
                        self.model.mode = .idle
                        self.model.openPanel(on: display)
                    } else if let display {
                        self.model.activeDisplay = display
                    }
                    self.model.openThread(id: id)
                }
            }
        }

        // File every settled agent run into Recent (XII: agent-to-Codex),
        // so the result outlives the in-panel card and the banner tap below has
        // a row to land on.
        AgentTaskManager.shared.onSettled = { [weak self] task in
            self?.model.recordAgentHistory(task)
        }

        // Runs that were still in flight when the app last went away (quit,
        // crash, kill): agent processes deliberately outlive the app (their
        // output goes to files, not pipes), so a run found still alive is
        // re-adopted in place — its card comes back, still running — and one
        // that finished while the app was gone comes back here as a normal
        // completion. Only a run that truly died files as interrupted. Every
        // settled shape lands in Recent via the same call.
        for recovered in AgentTaskManager.shared.recoverInterruptedRuns() {
            model.recordAgentHistory(recovered)
        }

        // A tap on an agent-Codex "task finished" banner: summon the panel and
        // reopen the run's Recent record (filed above just before the banner
        // posted) — the same routing as an answer tap.
        NotificationCenter.default.addObserver(
            forName: NotificationService.agentTapped,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self else { return }
                guard self.productServicesStarted else {
                    self.presentRestrictedSettings()
                    return
                }
                NSApp.activate(ignoringOtherApps: true)
                let display = self.displayForSummon()
                withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                    if !self.model.open {
                        self.model.mode = .idle
                        self.model.openPanel(on: display)
                    } else if let display {
                        self.model.activeDisplay = display
                    }
                    if let id = note.userInfo?[NotificationService.threadIDKey] as? UUID {
                        self.model.openThread(id: id)
                    }
                }
            }
        }

        // ⌘, opens Settings — but ONLY when Notch is frontmost, so it never
        // steals the standard "Preferences" shortcut from whatever app the user
        // is actually in. A *local* NSEvent monitor sees only key events
        // delivered to our own windows (unlike Carbon's process-wide
        // RegisterEventHotKey, which fired ⌘, from anywhere and shadowed every
        // other app). It posts the same request the in-panel gear does, so both
        // share one open path.
        settingsHotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Installed at launch, so it runs ahead of the Shortcuts recorder's
            // monitor and would swallow ⌘, before it could ever be recorded.
            guard !ShortcutRecording.isActive else { return event }
            if event.keyCode == UInt16(kVK_ANSI_Comma),
               event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
                NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
                return nil // swallow it so it doesn't also beep / insert a comma
            }
            return event
        }

        // The configurable global summon shortcut (default: double-tap ⌥). A
        // double-tap is detected by watching `flagsChanged`; a recorded chord uses
        // the same Carbon mechanism as ⌘, (fires from anywhere, no accessibility
        // permission). User-editable in Settings → General, so it re-registers on
        // change.
        registerSummonHotKey()
        NotificationCenter.default.addObserver(
            forName: .summonHotKeyChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.registerSummonHotKey()
            }
        }
        registerPromptHotKeys()
        if ForceClickFeature.isEnabled {
            // The press draws itself while it is still being decided, so the gesture
            // stops being a coin flip (`ForceClickHerald`). The cue grows into exactly
            // the capsule the composer opens with, at the same spot.
            selectedTextForceClick = ForceClickMonitor(
                progress: { [weak self] reached in
                    MainActor.assumeIsolated {
                        guard let reached else { return ForceClickHerald.shared.cancel() }
                        // The press draws the composer window itself now, so it needs
                        // the model the window will be built against.
                        guard let self else { return }
                        ForceClickHerald.shared.update(progress: reached, model: self.model)
                    }
                },
                shouldIgnorePress: { [weak self] in
                    self?.model.utilityOverlayPresented == true
                },
                action: { [weak self] in
                    // The cue stops being a cue here: it stretches out into the capsule
                    // itself, and the window is held back until that shape is standing
                    // still, so the two are never on screen disagreeing.
                    ForceClickHerald.shared.expand()
                    self?.runSelectedTextShortcut(grownFromPressure: true)
                })
        }
        NotificationCenter.default.addObserver(
            forName: .promptShortcutsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.registerPromptHotKeys()
            }
        }
        // Recording a chord takes every global registration offline for the
        // duration: a live Carbon hot key eats its own chord before any app sees
        // a key event, so the recorder could never observe the keys Notch already
        // owns. Both sets are rebuilt from the (possibly just-changed) stores when
        // recording ends.
        NotificationCenter.default.addObserver(
            forName: .shortcutRecordingChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.registerSummonHotKey()
                self?.registerPromptHotKeys()
            }
        }
    }

    private func applyEntitlement(_ state: LicenseState, service: LicenseService) {
        if state.allowsProductServices {
            // Activated while running work was still finishing: nothing was torn
            // down, so the product simply carries on.
            endLicenseGrace(stopped: 0)
            LicenseBlockGraceStatus.shared.clear()
            if productServicesWereSuspended {
                relaunchForCleanStart()
                return
            }
            startProductServices()
        } else if state.shouldPresentRestrictedSettings {
            suspendProductServicesAfterRunningWork()
        }
    }

    // MARK: - License block grace (LIC-02)

    /// The block takes effect for new work at once: every entry point (Ask,
    /// agent start, follow-up, resume, prompt shortcut) reads the license state
    /// itself. Work already running is not killed on the spot, because a SIGTERM
    /// in the middle of an agent's edit leaves the repository half changed.
    /// Instead it gets up to `LicenseBlockGrace.limit` to finish, the notch stays
    /// up so its cards and approvals can still be answered, and Settings → About
    /// says what is happening. The full suspension runs when the last round ends
    /// or at the deadline, whichever comes first.
    private func suspendProductServicesAfterRunningWork() {
        guard productServicesStarted else {
            suspendProductServices()
            return
        }
        let status = LicenseBlockGraceStatus.shared
        guard !status.isActive else { return }
        let running = runningProductWork()
        guard running > 0 else {
            suspendProductServices()
            return
        }
        // Queued follow-ups are new work, so they go now rather than at the end.
        AgentTaskManager.shared.dropQueuedFollowUpsForLicenseBlock()
        let now = Date()
        status.begin(LicenseBlockGrace(startedAt: now), runningWork: running, now: now)
        presentRestrictedSettings()
        licenseGraceTimer?.invalidate()
        licenseGraceTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.advanceLicenseGrace() }
        }
    }

    private func advanceLicenseGrace() {
        let status = LicenseBlockGraceStatus.shared
        guard let grace = status.grace else {
            endLicenseGrace(stopped: 0)
            return
        }
        let now = Date()
        let running = runningProductWork()
        switch grace.step(runningWork: running, now: now) {
        case .keepWaiting:
            status.update(runningWork: running, now: now)
        case .finished:
            endLicenseGrace(stopped: 0)
            suspendProductServices()
        case .deadlineReached:
            endLicenseGrace(stopped: running)
            suspendProductServices()
        }
    }

    /// Stops the grace timer. `stopped` is recorded for the license card only
    /// when a grace was actually running.
    private func endLicenseGrace(stopped: Int) {
        licenseGraceTimer?.invalidate()
        licenseGraceTimer = nil
        if LicenseBlockGraceStatus.shared.isActive {
            LicenseBlockGraceStatus.shared.end(stopped: stopped)
        }
    }

    /// Agent runs (CLI processes and Codex app-server turns), Ask rounds still
    /// streaming (on screen or detached) and file tray conversions. A long
    /// video can outlast the grace; `suspendProductServices` stops it then.
    private func runningProductWork() -> Int {
        AgentTaskManager.shared.runningTasks.count + model.roundsInFlight
            + FileConversionService.shared.running.count
    }

    /// The trial expired (or the license was refused) while the app was running,
    /// and the user has now activated. `startProductServices` adds its
    /// NotificationCenter observers without keeping their tokens, so running it
    /// twice in one process would make every handler fire twice. A fresh process
    /// starts once, cleanly; the single-instance guard retires this one.
    private func relaunchForCleanStart() {
        guard !relaunchInFlight else { return }
        relaunchInFlight = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL,
                                           configuration: configuration) { _, error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if error == nil {
                        NSApp.terminate(nil)
                    } else {
                        // The relaunch could not start. Running with doubled
                        // observers is better than leaving a paying user with
                        // no notch at all, so start in place.
                        self.relaunchInFlight = false
                        self.productServicesWereSuspended = false
                        self.startProductServices()
                    }
                }
            }
        }
    }

    /// The Agentic-mode preference owns every approval transport. With it off,
    /// closing the sockets makes existing terminal hooks fail open to their
    /// native prompts; with it on, the same bridges resume their normal Notch
    /// approval route.
    /// The AI-only launch work: resolving the agent CLIs (each one spawned once
    /// for a smoke test) and refreshing the remote model manifest. Runs once,
    /// at launch in Agentic mode or when Agentic mode is first turned on, and
    /// never while it is off (SET-03).
    private func warmUpAgenticServicesIfNeeded() {
        guard agenticWarmUpsArmed, !agenticWarmUpsDone, capabilities.agenticModeEnabled else { return }
        agenticWarmUpsDone = true
        CodexCLIService.warmUp()
        ClaudeCLIService.warmUp()
        GrokCLIService.warmUp()
        PiCLIService.warmUp()
        // Refresh the curated model manifest (shortlists + default models,
        // hot-updated from the website), deferred past launch so it never
        // competes with first paint.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await RemoteModelManifest.refreshIfDue()
        }
    }

    private func applyAgenticMode(_ enabled: Bool) {
        guard productServicesStarted else { return }
        if enabled {
            warmUpAgenticServicesIfNeeded()
            ClaudeHookBridge.shared.startIfNeeded()
            CodexTerminalHookBridge.shared.startIfNeeded()
            CodexTerminalHookBridge.shared.inspectGlobalHookConfiguration()
        } else {
            model.suspendForAgenticModeDisabled()
            AgentTaskManager.shared.suspendForAgenticModeDisabled()
        }
    }

    /// Reaching the seven-day boundary in a running process removes every entry
    /// point we own and closes the product surface before opening Settings →
    /// About. A later successful activation starts a fresh set of panels and
    /// monitors.
    private func suspendProductServices() {
        guard productServicesStarted else {
            presentRestrictedSettings()
            return
        }
        productServicesStarted = false
        productServicesWereSuspended = true
        FileConversionService.shared.cancelAll()

        ProductRuntimeSuspension(
            cancelModelWork: { [weak self] in
                self?.model.suspendForLicenseBlock()
            },
            cancelAgentWork: {
                AgentTaskManager.shared.suspendForLicenseBlock()
            },
            closeProductWindows: { [weak self] in
                guard let self else { return }
                DetachedSessionWindowController.closeAllForLicenseBlock()
                HistoryArchiveWindowController.shared.closeForLicenseBlock()
                SettingsWindowController.shared.closeForLicenseBlock()
                self.panels.values.forEach { $0.close() }
                self.panels.removeAll()
                self.panelMetrics.removeAll()
                // Close any AppKit/SwiftUI product window not owned by one of the
                // explicit controllers above. Restricted Settings is presented
                // only after this sweep. Two kinds of window are not product
                // surfaces and are left to their owners: the status item's own
                // window (closing it can take the menu bar icon, the only route
                // back to Buy and Activate, off screen) and open/save panels,
                // which are cancelled so a modal session ends the normal way
                // instead of losing its window underneath it.
                for window in NSApp.windows {
                    if let panel = window as? NSSavePanel {
                        if panel.isVisible { panel.cancel(nil) }
                    } else if !Self.isStatusBarWindow(window) {
                        window.close()
                    }
                }
            },
            removeProductEntryPoints: { [weak self] in
                self?.removeProductEntryPointsForLicenseBlock()
            },
            presentRestrictedSettings: { [weak self] in
                self?.presentRestrictedSettings()
            }
        ).execute()
    }

    /// AppKit hosts each status item's button in a private `NSStatusBarWindow`
    /// that is listed in `NSApp.windows` like any other window.
    private static func isStatusBarWindow(_ window: NSWindow) -> Bool {
        NSStringFromClass(type(of: window)).contains("StatusBar")
    }

    /// The only recovery surface for an expired trial or invalid license. This
    /// deliberately reuses Settings instead of creating a second licensing
    /// window, and the Settings view itself limits its sidebar to About.
    private func presentRestrictedSettings() {
        model.settingsSection = InlineSettingsView.Section.about.rawValue
        SettingsWindowController.shared.present(model: model)
    }

    private func removeProductEntryPointsForLicenseBlock() {
        capabilityRefreshTask?.cancel()
        capabilityRefreshTask = nil
        openObserver?.cancel()
        openObserver = nil
        summonHotKey = nil
        summonDoubleTap = nil
        promptHotKeys.removeAll()
        promptDoubleTaps.removeAll()
        selectedTextForceClick = nil
        isCapturingSelection = false
        // Keep the status item available: it exposes the license recovery menu
        // while the product-specific shortcut and panel entry points are gone.
        menuBar?.suspendForLicenseBlock()
        if let settingsHotKeyMonitor {
            NSEvent.removeMonitor(settingsHotKeyMonitor)
            self.settingsHotKeyMonitor = nil
        }
        NSApp.setActivationPolicy(.accessory)
    }

    /// A fresh install cannot safely prompt for every protected capability at
    /// launch. Instead it names the concrete consequences once and sends the
    /// user to the existing per-permission controls when they choose to set up.
    private func presentPermissionBriefingIfNeeded() {
        guard OnboardingService.shared.shouldShowPermissionBriefing else { return }
        OnboardingService.shared.markPermissionBriefingShown()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self else { return }
            let alert = NSAlert()
            alert.messageText = L("onboarding.permissions.title")
            alert.informativeText = L("onboarding.permissions.body")
            alert.addButton(withTitle: L("onboarding.permissions.review"))
            alert.addButton(withTitle: L("onboarding.permissions.notNow"))
            let response = alert.runModal()
            guard response == .alertFirstButtonReturn else { return }
            self.model.settingsSection = InlineSettingsView.Section.global.rawValue
            NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
        }
    }

    /// Connect the banner watcher to the notification store.
    private func startAlertBannerWatch() {
        let store = AlertFeedStore.shared
        let watcher = AlertBannerWatcher.shared

        watcher.onBanner = { banner in
            store.ingest(banner, now: Date())
        }
        watcher.onVanished = { token in
            store.bannerVanished(token: token, now: Date())
        }
        watcher.onVisible = { token in
            store.bannerIsVisible(token: token, now: Date())
        }
        watcher.start()
    }

    /// (Re)register the global summon shortcut from the persisted config. Dropping
    /// the old `HotKey`/monitor unregisters it (deinit), so this is also how
    /// "disabled" takes effect: when the config is off we just clear both refs.
    private func registerSummonHotKey() {
        summonHotKey = nil
        summonDoubleTap = nil
        guard productServicesStarted else { return }
        let config = SummonHotKey.current
        guard config.enabled, !ShortcutRecording.isActive else { return }

        let fire: () -> Void = { [weak self] in
            guard let self else { return }
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                self.model.toggleSummon(on: self.displayForSummon())
            }
        }

        if config.isDoubleTap {
            summonDoubleTap = DoubleTapModifierMonitor(carbonModifier: config.doubleTapModifier,
                                                       action: fire)
        } else {
            summonHotKey = HotKey(keyCode: config.keyCode, modifiers: config.modifiers, action: fire)
        }
    }

    /// Replace the complete dynamic registration set. Dropping the old dictionary
    /// unregisters every prior Carbon hot key through `HotKey.deinit`, then each
    /// ready row claims its new chord exactly once.
    private func registerPromptHotKeys() {
        promptHotKeys.removeAll()
        promptDoubleTaps.removeAll()
        guard productServicesStarted else { return }
        guard !ShortcutRecording.isActive else { return }

        for binding in PromptShortcutStore.current where binding.canRunFromHotKey {
            guard let chord = binding.shortcut else { continue }
            let id = binding.id
            let fire: () -> Void = { [weak self] in
                self?.runPromptShortcut(id: id)
            }
            if let modifier = chord.doubleTapModifier {
                promptDoubleTaps[id] = DoubleTapModifierMonitor(
                    carbonModifier: modifier,
                    action: fire
                )
            } else {
                guard let hotKey = HotKey(keyCode: chord.keyCode,
                                          modifiers: chord.modifiers,
                                          action: fire) else { continue }
                promptHotKeys[id] = hotKey
            }
            // Backward compatibility: a ready shortcut created before names
            // existed has `name == nil`. Ask the AI for its name once — the
            // `/` menu then shows the named row instead of a raw prompt slice.
            // `ensurePromptShortcutName` is idempotent and re-registration only
            // runs on launch or a shortcuts change, so this never re-names.
            if binding.isReady { model.ensurePromptShortcutName(binding) }
        }
    }

    /// Capture the outside selection before opening Notch (activation changes the
    /// system focused element), then start a fresh Chat and submit immediately.
    /// Missing/unsupported selections deliberately do not fall back to clipboard.
    private func runPromptShortcut(id: UUID) {
        guard productServicesStarted else {
            presentRestrictedSettings()
            return
        }
        guard let binding = PromptShortcutStore.shortcut(id: id), binding.canRunFromHotKey else { return }

        // While the `/` menu owns the active prompt, the chord printed beside a
        // visible shortcut row means "pick this row". Sending it through the
        // ordinary global path would instead try to capture selected text from
        // NotchFlow's own `/` field; there is no outside selection at that point, so
        // the chord appeared to do nothing. Keep the global selection behaviour
        // everywhere else, including when a stale open panel is not the key one.
        if panels.values.contains(where: \.isKeyWindow), model.slashMenuOpen,
           let match = model.slashMatches.first(where: {
               guard case .shortcut(let shortcut) = $0 else { return false }
               return shortcut.id == id
           }) {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                model.applySlashCommand(match)
            }
            return
        }

        captureSelectedText { [weak self] selectedText, triggerPoint, sourceApplication in
            guard let self else { return }
            if binding.opensInPointerWindow {
                self.model.runPromptShortcutInWindow(
                    shortcutID: id,
                    prompt: binding.prompt,
                    selectedText: selectedText,
                    pin: binding.pin,
                    title: binding.displayName,
                    near: triggerPoint,
                    sourceApplication: sourceApplication)
            } else {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    self.model.runPromptShortcut(prompt: binding.prompt,
                                                 selectedText: selectedText,
                                                 pin: binding.pin,
                                                 on: self.displayForSummon())
                }
            }
        }
    }

    /// The fixed no-prompt action: capture first, then open its one-off composer
    /// in the configured destination. The destination is read at fire time, so a
    /// settings change never needs to rebuild the chord registration to take effect.
    ///
    /// `grownFromPressure` means a force click is already drawing the capsule at the
    /// pointer (`ForceClickHerald`). The window then waits for that stretch to
    /// settle before it appears — a selection that answers instantly would otherwise
    /// open the real composer over a cue still mid-flight.
    private func runSelectedTextShortcut(grownFromPressure: Bool = false) {
        let config = SelectedTextShortcutStore.current
        let open: (String, NSPoint, NSRunningApplication?) -> Void = {
            [weak self] selectedText, triggerPoint, sourceApplication in
            guard let self else { return }
            if config.opensInPointerWindow {
                DetachedSessionWindowController.presentCompactShortcutComposer(
                    shortcutID: SelectedTextShortcutStore.actionID,
                    selectedText: selectedText,
                    model: self.model,
                    near: triggerPoint,
                    sourceApplication: sourceApplication,
                    forceTouch: grownFromPressure)
            } else {
                // The composer is opening in the notch, nowhere near the pointer:
                // only the pointer-side window inherits the cue's geometry and
                // takes it off screen (`takeOverFromPressureCue`). Here the cue
                // has to let go itself, or it stays standing where the press was.
                ForceClickHerald.shared.abort()
                withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                    self.model.openPromptShortcutComposer(
                        selectedText: selectedText,
                        on: self.displayForSummon())
                }
            }
        }
        // A fired press always gets its composer. The cue is drawn before anyone
        // knows whether there is a selection, so it waits for the stretch to settle
        // either way and the window takes its place.
        let deliver: (String, NSPoint, NSRunningApplication?) -> Void = { text, point, app in
            guard grownFromPressure else { return open(text, point, app) }
            ForceClickHerald.shared.whenExpanded { open(text, point, app) }
        }
        // Did the box already open on an empty first read? Everything that lands
        // later then only ever ADDS to it — re-opening would throw away a draft
        // the user has already started typing into it.
        var openedEarly = false
        captureSelectedText(
            pointed: grownFromPressure,
            // The direct AX read and short clipboard probe found nothing — which
            // is the common case for a press that wasn't on a selection at all,
            // and for a browser whose web tree is still cold. The composer opens
            // now rather than after the remaining wake-up ladder; a late AX result
            // can still arrive into the open window.
            //
            // Only the pointer-side destination takes this: unfolding the notch a
            // beat early and then having context appear underneath is a bigger
            // move than the wait it saves.
            firstPassEmpty: config.opensInPointerWindow ? { point, app in
                openedEarly = true
                deliver("", point, app)
            } : nil,
            // Nothing selected is not a failure — it's an ordinary Ask. The same
            // composer opens with no context: no badge, and a line that stands on
            // its own (`startPromptShortcutRound` already sends it that way).
            noSelection: { point, app in
                guard !openedEarly else { return }
                deliver("", point, app)
            },
            // Denied, or a capture already in flight: no composer is coming, so the
            // cue has to be taken off screen. Left standing it is a glass pill above
            // every window that takes no click and no key, with the herald latched
            // mid-stretch so no later press can even redraw it.
            unavailable: {
                guard grownFromPressure else { return }
                ForceClickHerald.shared.abort()
            },
            action: { text, point, app in
                guard openedEarly else { return deliver(text, point, app) }
                DetachedSessionWindowController.attachCompactSelection(
                    shortcutID: SelectedTextShortcutStore.actionID, text: text)
            })
    }

    /// Shared selection edge for both kinds of global action. Nothing activates
    /// NotchFlow before capture completes, so the source app keeps its selection and
    /// accessibility focus throughout the browser wake-up retry.
    ///
    /// The two endings that aren't a captured selection are told apart, because
    /// they mean opposite things. **`noSelection`** is a normal outcome — the
    /// pointer simply wasn't on any text — and carries the same trigger context as
    /// a hit, so a caller can go on and open something anyway. **`unavailable`** is
    /// the capture not being possible at all (accessibility denied, or another
    /// capture still running); nothing follows it. Both used to be a bare `return`,
    /// which left whatever the caller had already put on screen standing there.
    private func captureSelectedText(
        pointed: Bool = false,
        firstPassEmpty: ((NSPoint, NSRunningApplication?) -> Void)? = nil,
        noSelection: @escaping (NSPoint, NSRunningApplication?) -> Void = { _, _ in },
        unavailable: @escaping () -> Void = {},
        action: @escaping (String, NSPoint, NSRunningApplication?) -> Void
    ) {
        // Capture at the chord edge, not after selection lookup: waking a browser's
        // accessibility tree can take a beat and the pointer may have moved by then.
        let triggerPoint = NSEvent.mouseLocation
        let sourceApplication = NSWorkspace.shared.frontmostApplication
        // The capture can now take a beat (waking a browser's accessibility tree),
        // so a second chord during that beat must not start a second round.
        guard !isCapturingSelection else { return unavailable() }
        isCapturingSelection = true
        // The capture answers immediately for a native app. If direct AX is empty,
        // it uses the still-focused source app for a short Command-C probe before
        // any early window can activate NotchFlow, then continues with app-scoped AX
        // retries if needed (see `SelectedTextCapture.current(completion:)`).
        // The early callback carries the SAME trigger context the late one does:
        // both were read at the chord edge, before anything moved.
        let early = firstPassEmpty.map { report in
            { report(triggerPoint, sourceApplication) }
        }
        ClipboardHistoryService.shared.capturePendingCopy()
        SelectedTextCapture.current(
            // A press is aimed at a spot on screen; a chord is not. Only the
            // press lets the capture skip a Command-C that would land on nothing
            // (`SelectedTextCapture.nothingToCopy(under:)`).
            pointedAt: pointed ? triggerPoint : nil,
            firstPassEmpty: early,
            pasteboardDidChange: { [weak self] in
                // The compatibility probe restored the user's pasteboard, but
                // restoration itself advances `changeCount`. Account for that
                // internal write so Copy Sense and the next Ask do not treat the
                // restored, older clipboard as a fresh user copy.
                // Clipboard history follows the same counter, and would list the
                // restored text again after the user cleared it.
                self?.model.rebaselineClipboardAfterInAppWrite()
                ClipboardHistoryService.shared.ignoreCurrentPasteboardContents()
            }
        ) { [weak self] result in
            guard let self else { return }
            self.isCapturingSelection = false
            switch result {
            case .text(let selectedText):
                action(selectedText, triggerPoint, sourceApplication)
            case .permissionRequired:
                unavailable()
                // A previous denial suppresses macOS's one-time alert, so the
                // exact privacy pane is the deterministic recovery path. It opens
                // once per launch: after that one explanation a press stays
                // quiet instead of throwing System Settings up every time (CLP-07).
                guard !self.accessibilityPaneShownThisLaunch else { return }
                self.accessibilityPaneShownThisLaunch = true
                guard let url = URL(string:
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                else { return }
                NSWorkspace.shared.open(url)
            case .noSelection:
                noSelection(triggerPoint, sourceApplication)
            }
        }
    }

    /// Bring whatever the user had highlighted in the app they came from into the
    /// idle prompt as context, so "translate this" needs no ⌘C first. Unlike the
    /// chord paths above this is unasked-for — it runs on every open — so it takes
    /// the ambient read: no permission prompt, no browser accessibility wake-up,
    /// and nothing at all unless the panel is sitting on a plain idle prompt (the
    /// model re-checks that when the answer lands, since the user may have started
    /// typing, opened settings or walked off during the read).
    ///
    /// Must be called on the synchronous open edge: a beat later NotchFlow is the
    /// frontmost app and there is no "app they came from" left to ask.
    private func carryInOutsideSelection() {
        guard model.acceptsSelectionContext else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let name = front?.localizedName
        SelectedTextCapture.ambient(front: front) { [weak self] selected in
            guard let self, let selected else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                self.model.attachSelectionContext(selected, from: name)
            }
        }
    }

    @objc private func screensChanged() {
        rebuildPanels()
    }

    /// Apply the persisted Dock-icon choice by setting the app's activation
    /// policy. Called at launch and whenever the Settings → General toggle flips.
    ///
    /// Switching to `.regular` mid-session doesn't reliably surface the Dock icon
    /// on its own — AppKit only commits the policy change once the app activates —
    /// so we follow a show with an explicit activation. The panels are
    /// non-activating overlays, so this never steals focus from them at rest; it
    /// just lets the Dock icon appear right after the user asks for it instead of
    /// on the next app switch. `.accessory` needs no such nudge.
    private func applyDockIconVisibility() {
        let visibility = DockIconVisibility.current
        NSApp.setActivationPolicy(visibility.activationPolicy)
        if visibility == .shown {
            NSApp.activate(ignoringOtherApps: true)
            // AppKit commits a mid-session activation-policy change on the next
            // main-loop turn. Reapply then so the newly-created tile cannot replace
            // the user's selected artwork with the bundle icon.
            DispatchQueue.main.async { [weak self] in
                self?.applyAppIconStyle()
            }
        }
    }

    /// Replace only the running app's icon artwork. The bundle's primary icon
    /// stays untouched, so a fresh install and every existing preference remain
    /// on the original design unless Dot is chosen in Appearance.
    private func applyAppIconStyle() {
        let dockTile = NSApp.dockTile
        let style = AppIconStyle.current
        switch style {
        case .original:
            // `nil` asks AppKit to restore the bundle's primary icon, including
            // the current system's own mask and material treatment.
            appIconDockView = nil
            dockTile.contentView = nil
            NSApp.applicationIconImage = nil
        case .dot:
            guard let image = style.image else { return }
            NSApp.applicationIconImage = image
            // Draw the selected artwork as the tile content as well. Merely
            // assigning `applicationIconImage` is not enough for this LSUIElement
            // app on macOS 26: the Dock keeps the bundle icon it installed when
            // the activation policy changed. A custom content view is AppKit's
            // explicit path for replacing that already-live tile.
            let bounds = NSRect(origin: .zero, size: dockTile.size)
            let container = NSView(frame: bounds)
            // Original's visible artwork occupies 80.47% of its source canvas;
            // Dot occupies 79.27%. The 1.5% optical correction is one visible
            // pixel at the current Dock size and keeps their heights aligned.
            let opticalScale: CGFloat = 1.015
            let imageSize = NSSize(
                width: bounds.width * opticalScale,
                height: bounds.height * opticalScale)
            let imageFrame = NSRect(
                x: (bounds.width - imageSize.width) / 2,
                y: (bounds.height - imageSize.height) / 2,
                width: imageSize.width,
                height: imageSize.height)
            let imageView = NSImageView(frame: imageFrame)
            imageView.image = image
            imageView.imageAlignment = .alignCenter
            imageView.imageScaling = .scaleProportionallyUpOrDown
            container.addSubview(imageView)
            appIconDockView = container
            dockTile.contentView = container
        }
        // The Dock does not guarantee an automatic redraw when its source image
        // changes. Force the visible tile to consume `applicationIconImage` now.
        dockTile.display()
    }

    // MARK: - Menu bar

    /// Build the status-item controller and put it on screen if the setting says
    /// so. Every action routes into a path the panel already owns — the menu adds
    /// no behaviour of its own, it just makes those paths reachable from the bar.
    /// Opens land on the screen the mouse is on (`displayForSummon`), same as ⌘,.
    private func installMenuBar() {
        if let menuBar {
            menuBar.apply()
            return
        }
        menuBar = MenuBarController(actions: MenuBarController.Actions(
            openNotch: { [weak self] in
                guard let self else { return }
                // Open, never toggle: a menu item labelled "Open Notch" that
                // closes the panel would be a lie. Already-open just migrates it
                // to this screen.
                self.summonFromMenuBar { model, display in
                    model.mode = .idle
                    model.openPanel(on: display)
                }
            },
            newChat: { [weak self] in
                self?.summonFromMenuBar { model, display in
                    model.newChat()
                    model.openPanel(on: display)
                }
            },
            openHistory: {
                NotificationCenter.default.post(name: .openHistoryArchiveRequested, object: nil)
            },
            openSettings: {
                NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
            },
            openAbout: { [weak self] in
                self?.model.settingsSection = InlineSettingsView.Section.about.rawValue
                NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
            },
            openModelSettings: { [weak self] in
                self?.model.settingsSection = "Model"
                NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
            },
            openWhatsNew: { [weak self] in
                self?.summonFromMenuBar { model, display in
                    model.openWhatsNew(on: display)
                }
            },
            checkForUpdates: { [weak self] in
                self?.checkForUpdatesFromMenu()
            },
            isAgenticModeEnabled: { [weak self] in
                self?.capabilities.agenticModeEnabled ?? true
            }
        ))
        menuBar?.apply()
    }

    /// Run a menu-driven open against the model, on the screen the mouse is on
    /// and inside the same spring every other summon uses. Activation is handled
    /// by the `$open` observer — a status-menu click leaves the previous app
    /// frontmost, so that path still records the right app to hand focus back to.
    private func summonFromMenuBar(_ body: @escaping (NotchModel, CGDirectDisplayID?) -> Void) {
        guard productServicesStarted else { return }
        let display = displayForSummon()
        withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
            body(model, display)
        }
    }

    // MARK: - App menu

    /// The "Check for Updates…" menu command's action (posted as
    /// `.checkForUpdatesRequested` from `NotchFlowApp`'s `.commands`): open the
    /// Settings window straight to the About pane (where the update UI lives) and
    /// kick off a user-initiated check, so the result — a spinner, an "up to date"
    /// note, or the Update button — shows right there.
    private func checkForUpdatesFromMenu() {
        guard productServicesStarted else { return }
        model.settingsSection = "About"
        UpdaterService.shared.checkManually()
        NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
    }

    // MARK: - Panel management

    /// The screens that should carry a notch island under the current setting.
    private func targetScreens() -> [NSScreen] {
        switch DisplayPlacement.current {
        case .all:     return NSScreen.screens
        case .builtIn: return preferredScreen().map { [$0] } ?? []
        }
    }

    /// Create/destroy/re-pin panels so exactly the screens in `targetScreens()`
    /// have one. Called at launch, on screen layout changes, and when the
    /// Display setting flips. Surviving panels are only repositioned — never
    /// torn down — so flipping the setting from inside the open settings panel
    /// doesn't slam that panel shut.
    private func startFileDragMonitor() {
        guard fileDragMonitor == nil else { return }
        let monitor = FileDragProximityMonitor(
            zones: { [weak self] in
                guard let self, !self.panelsHiddenForSecurePrompt else { return [] }
                return self.panels.map { FileDragProximityMonitor.zone(for: $0.value.frame, display: $0.key) }
            },
            onApproach: { [weak self] display in
                guard let self else { return false }
                // Same as the island's own drop target does on contact: unfurl
                // and bring the File tray forward, just earlier.
                let opening = !self.model.isOpen(on: display)
                if opening { self.model.openPanel(on: display) }
                withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                    self.capabilities.beginIncomingFileDrag(
                        composingAgentTask: self.capabilities.agenticModeEnabled
                            && !AgentEngine.available.isEmpty
                            && self.model.agentComposeActive)
                }
                return opening
            },
            onDragEnded: { [weak self] display in
                // Released somewhere else: fold back, as a hover that left would.
                // A beat later than the drop itself, so a drop onto the island
                // has landed and the pointer check sees where it ended up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    guard let self,
                          self.model.isOpen(on: display),
                          self.model.pointerInsideIsland(on: display, slop: 8) == false else { return }
                    self.model.collapseOnLeave(from: display)
                }
            },
            onRelease: { [weak self] in
                withAnimation(.easeOut(duration: 0.18)) {
                    self?.capabilities.endIncomingFileDrag()
                }
            })
        monitor.start()
        fileDragMonitor = monitor
    }

    /// Watch the pointer so each panel takes the mouse only over its island
    /// (DSP-01, `PanelPointerPolicy`). Mouse monitors need no permission. The
    /// global monitor sees the pointer over other apps (where an ignoring panel
    /// sends it); the local one sees it over NotchFlow's own windows.
    private func startPanelPointerGate() {
        guard panelPointerMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp,
        ]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePanelPointerGate() }
        }) {
            panelPointerMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.updatePanelPointerGate() }
            return event
        }) {
            panelPointerMonitors.append(local)
        }
        updatePanelPointerGate()
    }

    private func updatePanelPointerGate() {
        let pointer = NSEvent.mouseLocation
        let buttonHeld = NSEvent.pressedMouseButtons != 0
        for (id, panel) in panels {
            let accepts = PanelPointerPolicy.acceptsMouse(
                pointer: pointer,
                interactiveRects: model.interactiveScreenRects(on: id),
                slop: model.isOpen(on: id) ? PanelPointerPolicy.openSlop : PanelPointerPolicy.restingSlop,
                buttonHeld: buttonHeld,
                currentlyAccepting: !panel.ignoresMouseEvents)
            if panel.ignoresMouseEvents == accepts { panel.ignoresMouseEvents = !accepts }
        }
    }

    private func setPanelsHiddenForSecurePrompt(_ hidden: Bool) {
        guard hidden != panelsHiddenForSecurePrompt else { return }
        panelsHiddenForSecurePrompt = hidden
        for panel in panels.values {
            if hidden {
                panel.orderOut(nil)
            } else {
                panel.orderFrontRegardless()
            }
        }
    }

    private func rebuildPanels() {
        guard productServicesStarted else { return }
        var live: Set<CGDirectDisplayID> = []
        for screen in targetScreens() {
            guard let id = screen.displayID else { continue }
            live.insert(id)
            if let existing = panels[id] {
                // A resolution or scaling change keeps the panel but invalidates
                // its numbers: the notch's width AND height in points both move
                // ("More Space" widens and deepens it, "Larger Text" shrinks it).
                // Repositioning alone left the tree drawing the geometry it was
                // born with, so the black zone no longer matched the cutout.
                // Re-injected only when the metrics really changed — every other
                // screen-parameter notification (display added, lid, Space) must
                // not rebuild a tree that is fine.
                let fresh = Self.metrics(for: screen, id: id, canvasWidth: canvasWidth)
                if panelMetrics[id] != fresh {
                    panelMetrics[id] = fresh
                    (existing.canvasView as? FirstMouseHostingView<AnyView>)?
                        .rootView = makeRoot(metrics: fresh)
                }
                position(existing, on: screen, id: id)
            } else {
                panels[id] = makePanel(on: screen, id: id)
            }
        }
        for (id, panel) in panels where !live.contains(id) {
            panelShrinks.removeValue(forKey: id)?.cancel()
            panel.close()
            panels.removeValue(forKey: id)
            // Drop the remembered geometry with the panel, so a display that
            // comes back is measured fresh rather than compared against numbers
            // from before it was unplugged.
            panelMetrics.removeValue(forKey: id)
        }
        // If the open island's screen just vanished (display unplugged, placement
        // narrowed mid-use), migrate it to a surviving screen instead of dropping
        // the user's conversation / half-edited settings on the floor.
        if let active = model.activeDisplay, panels[active] == nil {
            model.activeDisplay = preferredScreen()?.displayID
        }
    }

    /// Build the transparent canvas panel for one screen, injecting per-screen
    /// metrics so the SwiftUI tree knows which display it's on, how tall its
    /// resting notch is, and whether to draw the camera dot.
    private func makePanel(on screen: NSScreen, id: CGDirectDisplayID) -> NotchPanel {
        let rect = NSRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight)
        let panel = NotchPanel(contentRect: rect)
        let metrics = Self.metrics(for: screen, id: id, canvasWidth: canvasWidth)
        panelMetrics[id] = metrics

        let hosting = FirstMouseHostingView(rootView: makeRoot(metrics: metrics))
        hosting.frame = rect
        // Fixed at the canvas size: the window may be cut to a band (see
        // `fitPanel`), and the tree must not relayout or constrain the window.
        hosting.sizingOptions = []
        // Let clicks pass through the transparent canvas to apps underneath;
        // only the glass form itself is interactive.
        panel.installCanvas(hosting)

        position(panel, on: screen, id: id)
        // A display added while a secure prompt is up joins the others offscreen.
        if !panelsHiddenForSecurePrompt { panel.orderFrontRegardless() }
        return panel
    }

    /// Cut a panel's window down to the band its island draws in while closed,
    /// and give it the whole canvas back the moment the island needs more.
    /// Growing is immediate; shrinking waits for the island to settle.
    private func fitPanel(_ id: CGDirectDisplayID, island: CGRect) {
        guard let panel = panels[id] else { return }
        let needed = neededPanelHeight(id, island: island)
        panelShrinks[id]?.cancel()
        if needed >= panel.visibleHeight {
            panel.setVisibleHeight(needed)
            return
        }
        let shrink = DispatchWorkItem { [weak self] in
            guard let self, let panel = self.panels[id],
                  let island = self.model.islandFrames[id] else { return }
            panel.setVisibleHeight(self.neededPanelHeight(id, island: island))
        }
        panelShrinks[id] = shrink
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: shrink)
    }

    /// The whole canvas while open; otherwise the island's bottom edge plus
    /// room for its glow and the hover peek.
    private func neededPanelHeight(_ id: CGDirectDisplayID, island: CGRect) -> CGFloat {
        if model.isOpen(on: id) { return canvasHeight }
        return min(canvasHeight, ceil(island.maxY) + 24)
    }

    /// The panel's SwiftUI root, as `AnyView` so the hosting view has a concrete
    /// type its `rootView` can be REPLACED on: a scaled-resolution change moves
    /// the notch's size in points, and the tree has to be handed the new numbers.
    private func makeRoot(metrics: NotchMetrics) -> AnyView {
        AnyView(
            ContentView(model: model, capabilities: capabilities, utilities: utilityCapabilities)
                .frame(width: canvasWidth, height: canvasHeight, alignment: .top)
                .environment(\.notchMetrics, metrics)
        )
    }

    /// Everything about a screen the island's tree needs, read fresh from the
    /// screen each time — this is what a resolution change invalidates.
    private static func metrics(for screen: NSScreen, id: CGDirectDisplayID,
                                canvasWidth: CGFloat) -> NotchMetrics {
        let hasNotch = screen.safeAreaInsets.top > 0
        return NotchMetrics(
                canvasWidth: canvasWidth,
                displayID: id,
                // The REAL hardware notch height, not the 32pt design constant:
                // the physical notch is ~37-38pt on notched MacBooks, and the
                // busy extension sits beside it over visible screen — a drawn
                // zone even a few px shorter reads as the extension "hanging"
                // above the notch's bottom edge. (Black-on-black hid the
                // mismatch for years; the extension exposed it.) The +1 is a
                // one-sided error margin: measurement/AA residue as DRAWN-TOO-
                // SHORT shows a step at the junction, while drawn-too-tall just
                // moves the whole continuous bottom edge down a hair — so bleed
                // 1pt past the inset and let any residue land on the invisible
                // side. (Screenshots can't verify this seam — the framebuffer
                // has no notch — so the margin, not calibration, is the fix.)
                restHeight: hasNotch ? screen.safeAreaInsets.top + 1
                                     : Self.menuBarHeight(of: screen),
                hasHardwareNotch: hasNotch,
                notchWidth: drawnNotchWidth(of: screen)
        )
    }

    /// The canvas, with one AppKit behaviour SwiftUI can't reach: a click that
    /// arrives while the panel isn't key is DELIVERED, not spent making it key.
    ///
    /// The island is an overlay you poke at without leaving whatever you were in,
    /// so it is almost never the key window when you reach for it. AppKit's
    /// default swallows that first press — which is exactly the press the click
    /// level's open gesture rides on, and it read as the notch ignoring the click
    /// (or needing a second one). Everything reachable in this panel is the
    /// user's own overlay; there is no "click to focus first" step to protect.
    private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    /// Center the canvas horizontally and flush its top edge to the very top of
    /// the screen, so the SwiftUI notch sits exactly where the hardware notch
    /// (or the menu bar, on external screens) is.
    private func position(_ panel: NSPanel, on screen: NSScreen, id: CGDirectDisplayID) {
        let full = screen.frame
        let x = full.midX - canvasWidth / 2
        // AppKit's origin is bottom-left; place the canvas so its top aligns
        // with the screen's top edge.
        let y = full.maxY - canvasHeight
        let frame = NSRect(x: x, y: y, width: canvasWidth, height: canvasHeight)
        (panel as? NotchPanel)?.setCanvasFrame(frame) ?? panel.setFrame(frame, display: true)
        // Tell the model where this canvas sits on screen and how tall its
        // resting notch is — the ground-truth pointer test that filters
        // synthetic hover enter/exit events needs both (see
        // `NotchModel.pointerInsideIsland`). Same formula as the metrics
        // injection in `makePanel`.
        let hasNotch = screen.safeAreaInsets.top > 0
        model.registerPanelFrame(
            frame,
            restHeight: hasNotch ? screen.safeAreaInsets.top + 1 : Self.menuBarHeight(of: screen),
            hardwareNotchWidth: Self.hardwareNotchWidth(of: screen),
            for: id)
    }

    /// The width of the screen's physical notch, measured from the gap between
    /// the two menu bar areas macOS lays items out in. Nil on screens with no
    /// cutout (external displays, non-notched Macs) — there the drawn island IS
    /// the notch, so the hover judgement falls back to the drawn width.
    ///
    /// Measured rather than assumed: `Tokens.notchWidth` is a drawing constant
    /// (192pt) chosen to overshoot the real cutout (~185pt on a 14"), and using
    /// it to decide hovers put a few points of the judgement zone on live menu
    /// bar to either side.
    private static func hardwareNotchWidth(of screen: NSScreen) -> CGFloat? {
        guard let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea else { return nil }
        let width = right.minX - left.maxX
        return width > 0 ? width : nil
    }

    /// What to DRAW as the resting black zone on `screen`: the measured cutout
    /// plus a fixed overhang each side. Follows the scaled resolution, so
    /// switching Displays → "More Space" (which widens the notch in points) or
    /// "Larger Text" (which narrows it) keeps the island fitted to the glass
    /// instead of to whatever one resolution the constant was tuned against.
    /// Falls back to the constant where there is no cutout to measure.
    private static func drawnNotchWidth(of screen: NSScreen) -> CGFloat {
        guard let measured = hardwareNotchWidth(of: screen) else { return Tokens.notchWidth }
        return measured + Tokens.notchDrawnOverhang
    }

    /// The resting-zone height for a notch-less screen: match the menu bar so
    /// the virtual notch nests inside it. `visibleFrame` already subtracts the
    /// menu bar from the top (the Dock only ever affects the bottom/sides);
    /// clamped so an auto-hidden menu bar can't yield a zero-height notch.
    private static func menuBarHeight(of screen: NSScreen) -> CGFloat {
        let h = screen.frame.maxY - screen.visibleFrame.maxY
        return h > 4 ? min(h, 40) : 24
    }

    /// The one screen the "Built-in display" placement uses; see
    /// `DisplayPlacement.singleScreen(among:)`.
    private func preferredScreen() -> NSScreen? {
        DisplayPlacement.singleScreen(among: NSScreen.screens)
    }

    /// Where a summoned-from-anywhere open (⌘,) should land: the screen the
    /// mouse is on when it has a panel, else the preferred screen.
    private func displayForSummon() -> CGDirectDisplayID? {
        if let id = NSScreen.containing(NSEvent.mouseLocation)?.displayID,
           panels[id] != nil {
            return id
        }
        return preferredScreen()?.displayID
    }
}

/// Which screens carry a notch island — persisted in `UserDefaults`, edited in
/// Settings → Appearance, consumed by `AppDelegate.rebuildPanels()`.
enum DisplayPlacement: String, CaseIterable, Identifiable {
    /// Every connected screen gets an island: the real notch on the built-in
    /// display, a menu-bar-height virtual notch on externals. The default —
    /// the point of the app is being one hover away wherever you're working.
    case all
    /// The classic single-panel behavior: one screen, chosen by
    /// `singleScreen(among:)`. The raw value stays "builtIn" so stored choices
    /// keep working; the card says "Main display" when no built-in screen is on.
    case builtIn

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all:     return L("placement.all")
        case .builtIn:
            return NSScreen.screens.contains(where: Self.isBuiltIn)
                ? L("placement.builtIn") : L("placement.main")
        }
    }

    /// The screen `.builtIn` puts its island on: the notched screen, else the
    /// built-in panel (a Mac laptop without a notch), else the primary display,
    /// the one holding the menu bar (lid closed, a desktop Mac). Never
    /// `NSScreen.main`: it follows the key window, which is the island itself
    /// while it is open, so the island could hop between external screens on
    /// every screen change (DSP-09).
    static func singleScreen(among screens: [NSScreen]) -> NSScreen? {
        screens.first(where: { $0.safeAreaInsets.top > 0 })
            ?? screens.first(where: isBuiltIn)
            ?? screens.first
    }

    /// Whether a screen is the Mac's own panel. A notch implies one; otherwise
    /// CoreGraphics knows.
    static func isBuiltIn(_ screen: NSScreen) -> Bool {
        if screen.safeAreaInsets.top > 0 { return true }
        guard let id = screen.displayID else { return false }
        return CGDisplayIsBuiltin(id) != 0
    }

    private static let key = "displayPlacement"
    static var current: DisplayPlacement {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(DisplayPlacement.init) ?? .all
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// How eagerly the resting notch unfurls under the pointer — persisted in
/// `UserDefaults`, edited in Settings → Appearance, consumed by
/// `NotchModel.hoverEntered`.
///
/// It exists because the resting hover strip spans the menu bar's full height,
/// so travelling along the bar past the notch must not unfurl the panel over
/// whatever the user was reaching for. The three hover levels are deliberately
/// distinct dwell times; a pass-through leaves before its timer can fire.
///
/// Declared low→high; the picker renders `allCases` in this order.
enum HoverSensitivity: String, CaseIterable, Identifiable {
    /// Hover never opens the panel. The notch acknowledges the pointer with a
    /// haptic tap and a few points of outward flex (`NotchModel.hoverPeek`), and
    /// a click is what unfurls it — the level for anyone whose pointer lives on
    /// the menu bar and who wants the island to stay folded until asked.
    case click
    /// Opens after the longest deliberate hover, protecting the menu bar from
    /// accidental crossings.
    case low
    /// The default: a brief dwell before opening.
    case balanced
    /// Hover opens on contact, whatever the approach looked like.
    case instant

    var id: String { rawValue }

    var label: String {
        switch self {
        case .click:    return L("hover.click")
        case .low:      return L("hover.low")
        case .balanced: return L("hover.balanced")
        case .instant:  return L("hover.instant")
        }
    }

    /// True on the level where hover alone never unfurls the panel — the one
    /// gate that has to run before a dwell is scheduled.
    var opensOnClickOnly: Bool { self == .click }

    /// The time the pointer must remain on the resting notch before it opens.
    /// Click has no hover-open path, so its delay is `nil`.
    var hoverOpenDelay: TimeInterval? {
        guard let level = HoverDwellPolicy.Level(rawValue: rawValue) else { return nil }
        return HoverDwellPolicy.openingDelay(for: level)
    }

    private static let key = "hoverSensitivity"

    /// Defaults to `.balanced`; an unknown stored value falls back to it too.
    static var current: HoverSensitivity {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(HoverSensitivity.init(rawValue:)) ?? .balanced
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// The artwork used by the running app in the Dock and app switcher. The bundle
/// keeps `AppIcon` as its primary icon; this small preference only overrides the
/// live `NSApplication` image when the user chooses the LED treatment.
enum AppIconStyle: String, CaseIterable, Identifiable {
    case original
    case dot

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return L("appIcon.original")
        case .dot: return L("appIcon.dot")
        }
    }

    var image: NSImage? {
        switch self {
        case .original:
            // The source `AppIcon` PNG has opaque black corners. Ask AppKit for
            // the bundle icon instead, so previews use the native app-icon
            // treatment rather than drawing the PNG's square canvas.
            return NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        case .dot:
            return NSImage(named: Self.systemUsesDarkAppearance
                           ? "DarkModeAppIcon"
                           : "LightModeAppIcon")
        }
    }

    private static var systemUsesDarkAppearance: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// Both catalog images already resolve to their visible app-icon bounds.
    /// Keeping one shared scale makes the two Appearance previews line up.
    var previewScale: CGFloat {
        1
    }

    private static let key = "appIconStyle"

    /// The original icon is deliberately the fallback for new and existing
    /// installs, including an unknown value left by a future build.
    static var current: AppIconStyle {
        get {
            guard AppIconStyleFeature.isEnabled else { return .original }
            let stored = UserDefaults.standard.string(forKey: key)
            // Migrate the short-lived three-card build: either LED choice now
            // means the single adaptive Dot style.
            if stored == "lightMode" || stored == "darkMode" { return .dot }
            return stored.flatMap(AppIconStyle.init(rawValue:)) ?? .original
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// Keeps the alternate icon implementation ready without exposing or applying
/// it in builds where the feature is not shipping yet.
enum AppIconStyleFeature {
    static let isEnabled = false
}

/// Whether the app shows an icon in the Dock — persisted in `UserDefaults`,
/// edited in Settings → General, consumed by `AppDelegate` to pick the
/// activation policy. Hidden by default: this is a notch overlay, so it ships
/// as a pure menu-bar-less accessory (`.accessory`); flipping it to shown makes
/// it a `.regular` app with a Dock icon for users who want one place to relaunch
/// or quit it from.
enum DockIconVisibility: String, CaseIterable, Identifiable {
    case hidden
    case shown

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hidden: return L("dock.hidden")
        case .shown:  return L("dock.shown")
        }
    }

    /// The `NSApplication.ActivationPolicy` this choice maps to. `.accessory`
    /// keeps the app off the Dock and out of the ⌘-Tab switcher (the overlay's
    /// natural home); `.regular` gives it a Dock icon and app menu.
    var activationPolicy: NSApplication.ActivationPolicy {
        switch self {
        case .hidden: return .accessory
        case .shown:  return .regular
        }
    }

    private static let key = "dockIconVisibility"
    static var current: DockIconVisibility {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(DockIconVisibility.init) ?? .hidden
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// Whether the app launches itself when the user logs in — backed by the system
/// login-item registry via `SMAppService.mainApp`, not `UserDefaults`. The OS is
/// the source of truth (the user can also remove the item in System Settings →
/// General → Login Items), so `isEnabled` reads the live status rather than a
/// cached flag. Off by default: nothing registers until the user asks for it in
/// Settings → General.
enum LaunchAtLogin {
    /// The live registration status of the main app as a login item.
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Registered but held by macOS until the user allows it in System
    /// Settings → General → Login Items. `register()` can succeed into this
    /// state, so the switch must not read it as a refusal and flip back.
    static var needsApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    /// What the Settings switch shows: on once the user asked for it, whether
    /// macOS has already allowed it or is still waiting for approval.
    static var isRequested: Bool {
        let status = SMAppService.mainApp.status
        return status == .enabled || status == .requiresApproval
    }

    /// Open System Settings → General → Login Items.
    static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Register or unregister the app as a login item. Throwing surfaces to the
    /// caller so the toggle can revert its optimistic state if the OS refuses
    /// (e.g. the item is disabled at the system level and needs the user to
    /// re-enable it in System Settings).
    static func setEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            // `register` throws if already registered as *disabled*; a plain
            // `.enabled` re-register is a no-op, so only act when the state differs.
            if service.status != .enabled { try service.register() }
        } else {
            // A registration still waiting for approval is unregistered too, or
            // switching it off would leave it to start once the user allows it.
            if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
        }
    }
}

extension NSScreen {
    /// The CoreGraphics display ID — the stable key panels are tracked by
    /// across layout changes.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
            .uint32Value
    }

    /// This screen's frame in CoreGraphics global coordinates — top-left origin,
    /// y growing *down* — the space `CGWindowListCopyWindowInfo` reports window
    /// bounds in. `NSScreen.frame` is bottom-left with the primary display at the
    /// origin, so flip about the primary display's top edge to compare a screen
    /// against a full-screen window's bounds.
    var cgFrame: CGRect {
        let primaryHeight = NSScreen.screens
            .first(where: { $0.frame.origin == .zero })?.frame.height ?? frame.height
        return CGRect(x: frame.minX,
                      y: primaryHeight - frame.maxY,
                      width: frame.width,
                      height: frame.height)
    }

    /// The screen a global pointer location sits on — the one answer every
    /// "which display is the user on right now?" question in the app goes
    /// through (panel summons, the pointer-side shortcut window).
    ///
    /// Not `NSMouseInRect(_:_:false)`, which used to do this job in two places:
    /// it deliberately owns only three of a rect's four edges (x ∈ [minX, maxX),
    /// y ∈ (minY, maxY]) so neighbouring *views* never both claim a point — and
    /// on stacked displays that hands a pointer resting exactly on the seam to
    /// the screen *below*. `CGRect.contains` has the same flaw mirrored (it drops
    /// the top edge, i.e. the menu-bar row). And when neither claimed the point,
    /// the callers fell back to `NSScreen.main` — the screen with the key window,
    /// which has nothing to do with where the mouse is.
    ///
    /// So: nearest screen by distance-to-frame. A point inside (or on any edge
    /// of) exactly one screen scores zero there and nowhere else; a genuine seam
    /// point is ambiguous by definition and resolves deterministically to the
    /// first of the two. The answer is never "whatever app is frontmost".
    static func containing(_ point: NSPoint) -> NSScreen? {
        screens.min {
            $0.frame.squaredDistance(to: point) < $1.frame.squaredDistance(to: point)
        }
    }
}

private extension CGRect {
    /// Zero when the point lies inside the rect or on any of its edges;
    /// otherwise the squared distance to the nearest edge.
    func squaredDistance(to p: CGPoint) -> CGFloat {
        let dx = max(minX - p.x, 0, p.x - maxX)
        let dy = max(minY - p.y, 0, p.y - maxY)
        return dx * dx + dy * dy
    }
}
