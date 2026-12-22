import AppKit
import ApplicationServices
import CoreLocation
import Carbon.HIToolbox
import Carbon.OpenScripting
import EventKit
import SwiftUI
import UserNotifications

@MainActor
extension InlineSettingsView {
    // MARK: - Agent

    /// The Agent category used to be a keyboard reference and nothing else — a
    /// first-class page that could not change a single thing about how agent runs
    /// behave. These are the knobs the agent surface actually reads: what a run is
    /// armed with, the two timings the roster judges sessions by, and how
    /// approvals reach the notch. The keyboard reference lives on Global, which
    /// stays reachable with agentic mode off.
    var agentSettingsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Runner")
                .captionLabel()
            agentEngineRow
            agentModelRow
            agentEffortRow
            Text("Sessions")
                .captionLabel()
                .padding(.top, 2)
            agentStalledAfterRow
            agentSessionWindowRow
            agentSubagentBadgeRow
            Text("Approvals")
                .captionLabel()
                .padding(.top, 2)
            agentRespectAutoModeRow
            agentApprovalSoundRow
            agentTerminalHooksRow
        }
    }

    /// Respect auto mode (`AgentAutoModePolicy`). NotchFlow's hooks were built
    /// before Claude's auto mode and Codex's auto-review existed, and a hook that
    /// answers overrides them, so every decision used to land in the notch.
    private var agentRespectAutoModeRow: some View {
        settingRow(label: "Respect auto mode",
                   info: "When on, Claude Code's auto mode and Codex's auto-review decide their own approvals, and the notch shows only what they would ask you. Runs you start from the notch use auto mode too. Turn off to approve Claude's commands and Codex's out-of-sandbox requests in the notch. Applies from the next task. Grok and PI never ask.",
                   aligned: true,
                   forceStacked: true) {
            Toggle("Respect auto mode", isOn: Binding(
                get: { respectsAutoMode },
                set: {
                    Haptics.levelChange()
                    respectsAutoMode = $0
                    AgentAutoModePolicy.respectsAutoMode = $0
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .tint(Tokens.text2)
        }
    }

    /// The approval Ping. Rate-limited to one per few seconds whatever this
    /// says (`ApprovalSoundLimiter`); off silences it entirely, for calls,
    /// recordings and anyone who would rather just see the card.
    private var agentApprovalSoundRow: some View {
        settingRow(label: "Approval sound",
                   info: "Play a sound when an agent asks for permission. A burst of requests plays it once.",
                   aligned: true,
                   forceStacked: true) {
            Toggle("Approval sound", isOn: Binding(
                get: { approvalSoundEnabled },
                set: {
                    Haptics.levelChange()
                    approvalSoundEnabled = $0
                    ApprovalSoundPolicy.isEnabled = $0
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .tint(Tokens.text2)
        }
    }

    /// Adds or removes NotchFlow's hooks in `~/.claude/settings.json` and
    /// `~/.codex/hooks.json`. Remove is also the uninstall step: dragging the
    /// app to the Trash cannot clean up files in another tool's folder.
    ///
    /// The button follows what is in those files (`terminalHooksPresent`), not
    /// the stored consent: consent recorded for a write that never landed used
    /// to offer Remove for hooks that were not there.
    private var agentTerminalHooksRow: some View {
        let installed = terminalHooks.terminalHooksPresent
        return settingRow(label: "Terminal approvals",
                          info: "Show approvals from Claude Code and Codex sessions started in Terminal. This adds NotchFlow's hooks to ~/.claude/settings.json and ~/.codex/hooks.json; removing them leaves every other hook as it is.",
                          aligned: true,
                          forceStacked: true) {
            VStack(alignment: .trailing, spacing: 4) {
                Button(installed ? "Remove terminal hooks" : "Add terminal hooks") {
                    if installed {
                        terminalHooks.removeTerminalHooks()
                    } else {
                        terminalHooks.allowTerminalHooks()
                    }
                }
                .controlSize(.small)
                terminalHookStatusLine
            }
        }
        .onAppear { terminalHooks.refreshTerminalHooksPresence() }
    }

    /// The uninstall half of `agentTerminalHooksRow`, for Global while agentic
    /// mode is off: the Agent page is gone then, but hooks added earlier are
    /// still in the CLIs' files and dragging the app to the Trash will not take
    /// them out. Shown only while there is something to remove: a removal that
    /// works takes the row away, one that cannot read a file keeps it, with the
    /// reason under the button.
    @ViewBuilder
    var terminalHooksRemovalRow: some View {
        if terminalHooks.terminalHooksPresent {
            settingRow(label: "Terminal hooks",
                       info: "NotchFlow's hooks are still in ~/.claude/settings.json or ~/.codex/hooks.json. Remove them before uninstalling; every other hook stays as it is.") {
                VStack(alignment: .trailing, spacing: 4) {
                    Button("Remove terminal hooks") { terminalHooks.removeTerminalHooks() }
                        .controlSize(.small)
                    terminalHookStatusLine
                }
            }
        }
    }

    @ViewBuilder
    private var terminalHookStatusLine: some View {
        if let status = terminalHooks.terminalHookStatus {
            Text(status)
                .font(.sf(10.5))
                .foregroundStyle(Tokens.text3)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Which CLI an armed task runs on. The compose row's model chip sets this as
    /// a side effect of picking a model; this is the direct statement of it, and
    /// the only place an engine can be armed without composing a task first.
    private var agentEngineRow: some View {
        settingRow(label: "Engine",
                   info: "Which agent CLI a new task runs on. Only installed, signed-in CLIs can be armed.",
                   aligned: true) {
            GlassMenu(title: model.agentArmedEngine.displayName) {
                ForEach(AgentEngine.offered, id: \.self) { engine in
                    Button {
                        selectAgentEngine(engine)
                    } label: {
                        // Unavailable means not installed OR not signed in; the
                        // services cannot tell the two apart for every engine.
                        menuOption(engine.isKnownUnavailable
                                       ? "\(engine.displayName) — not set up"
                                       : engine.displayName,
                                   selected: engine == model.agentArmedEngine)
                    }
                    .disabled(engine.isKnownUnavailable)
                }
            }
        }
    }

    /// The armed run's model. Listed from the engine's own catalog — never a
    /// hardcoded ladder — so a retired id can't be armed here (see
    /// `AgentEngine.modelChoices`).
    private var agentModelRow: some View {
        let choices = model.agentArmedEngine.modelChoices
        let current = choices.first { $0.id == model.agentModelID }
        return settingRow(label: "Model",
                          info: "The model an armed task runs on. Read from the CLI's own catalog.",
                          aligned: true) {
            GlassMenu(title: current?.label ?? "\(model.agentArmedEngine.displayName) default") {
                ForEach(choices, id: \.self) { choice in
                    Button { model.selectAgentModel(choice) } label: {
                        menuOption(choice.label, selected: choice.id == model.agentModelID)
                    }
                }
            }
        }
    }

    /// Reasoning effort, offered only where the engine+model pair actually takes
    /// one. An engine with no adjustable effort gets a plain caption instead of a
    /// menu naming a dial that isn't connected to anything.
    @ViewBuilder
    private var agentEffortRow: some View {
        let choices = model.agentArmedEngine.effortChoices(forModelID: model.agentModelID)
        settingRow(label: "Reasoning",
                   info: "How hard the model thinks. Only the levels this engine and model accept are listed.",
                   aligned: true) {
            if choices.isEmpty {
                Text("Not adjustable for this model")
                    .font(.sf(12))
                    .foregroundStyle(Tokens.text3)
            } else {
                GlassMenu(title: model.agentEffort.map(Self.effortLabel) ?? "CLI default") {
                    Button { model.agentEffort = nil } label: {
                        menuOption("CLI default", selected: model.agentEffort == nil)
                    }
                    ForEach(choices, id: \.self) { effort in
                        Button { model.agentEffort = effort } label: {
                            menuOption(Self.effortLabel(effort), selected: model.agentEffort == effort)
                        }
                    }
                }
            }
        }
    }

    /// When a silent turn stops being believed. Raise it for work that runs long
    /// single tools; lower it to see abandoned turns marked sooner.
    private var agentStalledAfterRow: some View {
        settingRow(label: "Mark stalled after",
                   info: "For Terminal sessions in the roster: a turn that has written nothing for this long is reported as interrupted rather than working.",
                   aligned: true,
                   forceStacked: true) {
            GlassMenu(title: Self.durationLabel(stalledAfter)) {
                ForEach(AgentSessionTerminal.stalledAfterChoices, id: \.self) { seconds in
                    Button {
                        stalledAfter = seconds
                        AgentSessionTerminal.stalledAfter = seconds
                    } label: {
                        menuOption(Self.durationLabel(seconds), selected: seconds == stalledAfter)
                    }
                }
            }
        }
    }

    /// How far back the transcript scan reaches. This is the cold-start cost dial:
    /// a shorter window is less to read on first launch, a longer one is the only
    /// way a session left open for days stays visible.
    private var agentSessionWindowRow: some View {
        settingRow(label: "Session history",
                   info: "How recently a transcript must have been written to put its session in the roster. Shorter windows make a cold start cheaper.",
                   aligned: true,
                   forceStacked: true) {
            GlassMenu(title: Self.durationLabel(sessionWindow)) {
                ForEach(AgentSessionObservation.activeFileWindowChoices, id: \.self) { seconds in
                    Button {
                        sessionWindow = seconds
                        AgentSessionObservation.activeFileWindow = seconds
                    } label: {
                        menuOption(Self.durationLabel(seconds), selected: seconds == sessionWindow)
                    }
                }
            }
        }
    }

    private var agentSubagentBadgeRow: some View {
        settingRow(label: "Sub-agent counts",
                   info: "Show how many sub-agents a session has running. A wide fan-out fills the roster with badges.",
                   aligned: true,
                   forceStacked: true) {
            Toggle("Sub-agent counts", isOn: Binding(
                get: { showsSubagents },
                set: {
                    Haptics.levelChange()
                    showsSubagents = $0
                    AgentDisplayPolicy.showsSubagents = $0
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .tint(Tokens.text2)
        }
    }

    private func selectAgentEngine(_ engine: AgentEngine) {
        guard engine != model.agentArmedEngine else { return }
        // Go through the same path the compose row's chip uses, so the model and
        // effort are re-clamped to what the new engine accepts. Arming an engine
        // while keeping the old engine's model id is how a run gets refused
        // outright (see `AgentEffortCatalog`).
        //
        // The model is the one last used on that engine, if its catalog still
        // lists it; otherwise the CLI's own default (no `--model` flag). Taking
        // the catalog's first entry used to pin the top, costliest model on
        // every engine switch.
        let choices = engine.modelChoices
        let recent = AgentModelMRU.entries(for: engine).first { entry in
            entry.model == nil || choices.contains { $0.id == entry.model }
        }
        let choice = recent.flatMap { entry in choices.first { $0.id == entry.model } }
            ?? AgentModelChoice(engine: engine, id: nil, label: engine.displayName)
        model.selectAgentModel(choice)
    }

    private static func effortLabel(_ effort: AgentEffort) -> String {
        switch effort {
        case .low:    return "Low"
        case .medium: return "Medium"
        case .high:   return "High"
        case .xhigh:  return "Extra high"
        case .max:    return "Max"
        case .ultra:  return "Ultra"
        }
    }

    /// Whole units only — every choice these menus offer is a round number of
    /// seconds, minutes, hours, or days, so nothing here has to render a fraction.
    private static func durationLabel(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        if total < 60 * 60 {
            let minutes = total / 60
            return minutes == 1 ? "1 minute" : "\(minutes) minutes"
        }
        if total < 24 * 60 * 60 {
            let hours = total / 3600
            return hours == 1 ? "1 hour" : "\(hours) hours"
        }
        let days = total / (24 * 60 * 60)
        return days == 1 ? "1 day" : "\(days) days"
    }
    // MARK: - Copy sensing

    /// Copy sensing: whether the *closed* notch watches ⌘C and offers to file a
    /// copied note/reminder (press ⌘C again to confirm). The prose ("press ⌘C
    /// again to confirm") lives in the ⓘ beside the title.
    var copySenseRow: some View {
        settingRow(label: L("general.copySense"), info: L("general.copySense.hint")) {
            Toggle(L("general.copySense"), isOn: Binding(
                get: { model.copySenseEnabled },
                set: { Haptics.levelChange(); model.copySenseEnabled = $0 }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .tint(Tokens.text2)
        }
    }

    /// Clipboard history is deliberately separate from copy sensing: sensing
    /// proposes a note/reminder, while history locally retains an item for the
    /// user to restore later from Utilities.
    var clipboardHistoryRow: some View {
        settingRow(label: "Clipboard history", info: "Keep recent copied text, files, and images while NotchFlow runs. Pinned text is also saved on this Mac, so it stays after a restart. Nothing is uploaded.") {
            Toggle("Clipboard history", isOn: Binding(
                get: { clipboardHistory.isEnabled },
                set: { Haptics.levelChange(); clipboardHistory.isEnabled = $0 }
            ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(Tokens.text2)
        }
    }
}
