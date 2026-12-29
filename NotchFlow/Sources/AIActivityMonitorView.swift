import SwiftUI

/// A compact monitor for the AI accounts and sessions currently visible to
/// NotchFlow. Context comes from the agents' transcripts; usage rows are
/// provider-reported consumption collected locally, never guessed plan quotas.
struct AIActivityMonitorView: View {
    @ObservedObject var sessions: AgentSessionActivityStore
    @ObservedObject var tasks: AgentTaskManager
    @State private var selectedID: String?
    /// The provider page the user picked, if any. Nil follows the selected
    /// project's own provider, so a Claude-only project doesn't open on an
    /// empty Codex page.
    @State private var pickedProvider: String?
    @State private var visibility = AIActivityProjectVisibility()
    private static let providerPages = ["Codex", "Claude", "Chat"]
    /// The scrollable body's height, matched to the File tray's (`NotchShelfView`)
    /// so the AI tab is the same compact surface as Utilities rather than a
    /// panel-length list.
    private static let listHeight: CGFloat = 122

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            let entries = projectEntries.filter { visibility.isVisible($0.id) }
            let selected = entries.first(where: { $0.id == selectedID }) ?? entries.first
            let selectedProvider = pickedProvider ?? selected.flatMap(Self.defaultProvider) ?? "Codex"
            EqualHeightUtilitiesLayout(spacing: 10) {
                projectList(entries: entries, selected: selected)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                projectDetail(entry: selected, provider: selectedProvider)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }

        }
    }

    /// One project row: recorded usage from TokenMeter joined with the live
    /// sessions in that folder.
    struct ProjectEntry: Identifiable {
        let id: String
        let project: String
        let providers: [String]
        let sessionCount: Int
        /// Live sessions only. A finished session's last context is not the
        /// project's context, so stored snapshots are not shown as current.
        let live: [AIActivityContextCandidate]
    }

    /// Historical usage is persisted in TokenMeter; live sessions join the same
    /// project immediately so Claude and Codex never split merely because one
    /// provider has not yet emitted a usage record. Context is per session, so
    /// it is kept per session here and resolved per provider in the card.
    private var projectEntries: [ProjectEntry] {
        // Usage recorded before background runs were filtered out still names
        // their folders (`~/.claude-mem/observer-sessions/-123`); those are
        // not the user's projects. Keys without a path (legacy bare names,
        // "No project") are kept as they were.
        let history = TokenMeter.shared.projectActivities().filter {
            !$0.project.contains("/") || AgentSessionOrigin.isUserFolder($0.project)
        }
        var live: [String: [AIActivityContextCandidate]] = [:]
        var order: [String] = history.map(\.project)
        func add(_ project: String, _ candidate: AIActivityContextCandidate) {
            if live[project] == nil, !order.contains(project) { order.append(project) }
            var list = live[project] ?? []
            // A NotchFlow-launched run is also visible as a transcript. Keep
            // one row per session: the transcript's freshness, and the window
            // the CLI reported when the run has one.
            if let id = candidate.sessionID.map(AIActivityProjectContext.canonicalSessionID),
               let index = list.firstIndex(where: { $0.sessionID.map(AIActivityProjectContext.canonicalSessionID) == id }) {
                let existing = list[index]
                list[index] = .init(provider: existing.provider, sessionID: existing.sessionID,
                                    used: existing.used ?? candidate.used,
                                    window: candidate.window ?? existing.window,
                                    lastActivityAt: existing.lastActivityAt ?? candidate.lastActivityAt)
            } else {
                list.append(candidate)
            }
            live[project] = list
        }
        for session in sessions.sessions {
            add(AIActivityProject.display(AgentSessionActivityStore.projectKey(for: session.launchDirectory)),
                .init(provider: Self.usageProvider(for: session.source.displayName), sessionID: session.id,
                      used: session.contextUsed, window: session.contextWindow,
                      lastActivityAt: session.lastActivityAt))
        }
        for task in tasks.tasks {
            add(AIActivityProject.display(AgentSessionActivityStore.projectKey(for: task.folder.path)),
                .init(provider: Self.usageProvider(for: task.engine.displayName), sessionID: task.sessionID,
                      used: task.contextUsed, window: task.contextWindow,
                      lastActivityAt: task.finishedAt ?? task.startedAt))
        }
        let entries = order.map { project -> ProjectEntry in
            let recorded = history.first { $0.project == project }
            let sessions = live[project] ?? []
            let providers = Set((recorded?.providers ?? []) + sessions.map(\.provider))
            return .init(id: project, project: project, providers: providers.sorted(),
                         sessionCount: AIActivityProjectContext.sessionCount(recorded: recorded?.sessionIDs ?? [],
                                                                              live: sessions),
                         live: sessions)
        }
        return entries.sorted { label($0, among: entries).localizedCaseInsensitiveCompare(label($1, among: entries)) == .orderedAscending }
    }

    /// Projects are keyed by full path; this is the short name shown for one.
    private func label(_ entry: ProjectEntry, among entries: [ProjectEntry]) -> String {
        AIActivityProject.label(for: entry.project, among: entries.map(\.project))
    }

    private func projectList(entries: [ProjectEntry], selected: ProjectEntry?) -> some View {
        card(
            title: "AI activity",
            caption: "\(TokenMeter.shared.reading.total.formatted()) recorded tokens",
            headerActionTitle: visibility.hiddenCount > 0 ? "Show hidden projects (\(visibility.hiddenCount))" : nil,
            headerAction: {
                withAnimation(.easeOut(duration: 0.18)) {
                    visibility.reset()
                }
            }
        ) {
            ScrollView(.vertical) {
                LazyVStack(spacing: 5) {
                ForEach(entries) { entry in
                    HStack(spacing: 4) {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            selectedID = entry.id
                            pickedProvider = nil
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "folder.fill").font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(entry.id == selected?.id ? Tokens.accent : Tokens.text3).frame(width: 15)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(label(entry, among: entries)).font(.sf(10.5, weight: .semibold)).lineLimit(1)
                                Text(entry.providers.joined(separator: " · ")).font(.sf(9.5, weight: .medium)).foregroundStyle(Tokens.text3).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            // Answers given in the notch itself count tokens
                            // but have no session to count.
                            if entry.sessionCount > 0 {
                                Text("\(entry.sessionCount) \(entry.sessionCount == 1 ? "session" : "sessions")")
                                    .font(.sf(9.5, weight: .semibold)).foregroundStyle(Tokens.text3).lineLimit(1)
                            }
                        }
                        .padding(.vertical, 6).padding(.horizontal, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain).foregroundStyle(Tokens.text2)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(entry.id == selected?.id ? Tokens.accent.opacity(0.15) : Color.white.opacity(0.04)))
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            visibility.hide(entry.id)
                            if selectedID == entry.id { selectedID = nil }
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Tokens.text3)
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.05), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(label(entry, among: entries)) from AI activity")
                    }
                }
                }
            }
            // Bounded here, not on the layout outside. This is what File tray and
            // Calendar do (`NotchShelfView`, `NotchUtilitiesView`): cap the SCROLL
            // body so the card has an intrinsic height the layout can measure, and
            // the surface stays the same size whether there are two projects or
            // twenty. Sized to match the File tray's own scroll region so the two
            // tabs read as the same kind of surface.
            .frame(height: Self.listHeight)
            .scrollIndicators(.hidden)
        }
    }

    @ViewBuilder
    private func projectDetail(entry: ProjectEntry?, provider: String) -> some View {
        card(title: "Usage") {
            // Bounded to the same body height as the list beside it. Both cards
            // are equalised by the layout, so leaving this one to grow would set
            // the whole surface's height no matter how short the list was — the
            // usage breakdown alone runs to eight rows. Capping both is what
            // keeps the tab the same compact size as Utilities.
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 7) {
                    detailContent(entry: entry, selectedProvider: provider)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: Self.listHeight)
            .scrollIndicators(.hidden)
        }
    }

    @ViewBuilder
    private func detailContent(entry: ProjectEntry?, selectedProvider: String) -> some View {
        Group {
            if let entry {
                Text(label(entry, among: projectEntries)).font(.sf(12, weight: .semibold)).foregroundStyle(Tokens.text1).lineLimit(1).help(entry.project)
                providerCarousel(selectedProvider)
                statRow("Sessions", entry.sessionCount.formatted())
                if let context = AIActivityProjectContext.reading(provider: selectedProvider, among: entry.live) {
                    // Context belongs to one session. With several live, say
                    // which one these numbers are.
                    statRow(context.liveSessions > 1 ? "Context (latest of \(context.liveSessions) live)" : "Context",
                            "\(context.used.formatted()) / \(context.window.formatted())")
                    statRow("Context remaining", context.remaining.formatted())
                    statRow("Context used", "\(context.percentUsed)%")
                }
                Divider().overlay(Color.white.opacity(0.08))
                let fiveHour = TokenMeter.shared.usage(provider: selectedProvider, window: .fiveHours, project: entry.project)
                let week = TokenMeter.shared.usage(provider: selectedProvider, window: .week, project: entry.project)
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(selectedProvider) usage").font(.sf(10.5, weight: .semibold)).foregroundStyle(Tokens.text2)
                    usageRow(title: "Last 5 hours", reading: fiveHour)
                    usageRow(title: "Last 7 days", reading: week)
                }
            }
        }
    }

    private func providerCarousel(_ selectedProvider: String) -> some View {
        HStack(spacing: 5) {
            ForEach(Self.providerPages, id: \.self) { provider in
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { pickedProvider = provider }
                } label: {
                    Text(provider)
                        .font(.sf(9.5, weight: .semibold))
                        .foregroundStyle(provider == selectedProvider ? Tokens.text1 : Tokens.text3)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(provider == selectedProvider ? Tokens.accent.opacity(0.18) : Color.white.opacity(0.05),
                                    in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show \(provider) usage")
            }
            Spacer(minLength: 0)
        }
    }

    private func usageRow(title: String, reading: TokenMeter.UsageWindow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title).font(.sf(9.5, weight: .medium)).foregroundStyle(Tokens.text3)
                Spacer(minLength: 4)
                Text(reading.total.formatted() + " tokens")
                    .font(.sf(9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Tokens.text1)
            }
            // Input includes cache reads and writes — on a long agent session
            // they are most of it, and they are what the provider reported.
            Text("In \(reading.input.formatted()) (incl. cache) · Out \(reading.output.formatted())")
                .font(.sf(8.5, weight: .medium).monospacedDigit())
                .foregroundStyle(Tokens.text4)
        }
    }

    private func card<Content: View>(title: String, caption: String? = nil,
                                     headerActionTitle: String? = nil,
                                     headerAction: (() -> Void)? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Text(title).font(.sf(11, weight: .semibold)).foregroundStyle(Tokens.text3)
                Spacer(minLength: 4)
                if let headerActionTitle, let headerAction {
                    Button(headerActionTitle, action: headerAction)
                        .buttonStyle(.plain)
                        .font(.sf(9.5, weight: .semibold))
                        .foregroundStyle(Tokens.accent)
                        .lineLimit(1)
                } else if let caption {
                    Text(caption).font(.sf(9, weight: .medium)).foregroundStyle(Tokens.text4).lineLimit(1)
                }
            }
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func statRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: 7) {
            Text(title).font(.sf(10.5, weight: .medium)).foregroundStyle(Tokens.text2)
            Spacer(minLength: 6)
            Text(value).font(.sf(10, weight: .semibold).monospacedDigit()).foregroundStyle(Tokens.text1).lineLimit(1)
        }
    }

    /// The page a project opens on: its own provider when it has exactly the
    /// pages' spelling of one, else the first it has.
    private static func defaultProvider(for entry: ProjectEntry) -> String? {
        let own = entry.providers.map(usageProvider)
        return providerPages.first { own.contains($0) }
    }

    private static func usageProvider(for name: String) -> String {
        switch name {
        case "Claude Code": "Claude"
        default: name
        }
    }
}
