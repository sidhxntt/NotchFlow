import SwiftUI

/// Settings → Stats' first card: what the agents did, over a day, a week or a
/// month. Drawn from `AgentWorkArchive`, which reads it from the session logs
/// Claude Code and Codex keep on this Mac.
struct StatsAgentWorkCard: View {
    let summaries: [AgentWorkRange: AgentWorkSummary]
    /// The logs are still being read for the first time.
    let isReading: Bool
    @Binding var range: AgentWorkRange

    private var summary: AgentWorkSummary { summaries[range] ?? .init() }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if summaries.values.allSatisfy({ $0.clock == 0 && $0.tokens.total == 0 }) {
                Text(L(isReading ? "stats.work.reading" : "stats.work.empty"))
                    .font(.sf(11))
                    .foregroundStyle(Tokens.text3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
            } else {
                figures
                StatsWorkBars(bars: summary.bars, range: range)
                HStack(alignment: .top, spacing: 18) {
                    StatsWorkShares(title: L("stats.work.projects"), shares: projects, limit: 7)
                    VStack(alignment: .leading, spacing: 10) {
                        StatsWorkShares(title: L("stats.work.agents"), shares: summary.agents, limit: 2)
                        StatsWorkShares(title: L("stats.work.models"), shares: models, limit: 4)
                    }
                }
            }
        }
        .padding(10)
        .recessedSurface(in: RoundedRectangle(cornerRadius: 10, style: .continuous), lit: false)
    }

    private var header: some View {
        HStack(spacing: 2) {
            Text(L("stats.work.title"))
                .font(.sf(12, weight: .semibold))
                .foregroundStyle(Tokens.text2)
            SettingInfo(L("stats.work.info"), about: L("stats.work.title"), glyph: 10, hit: 13)
            if isReading, summary.clock > 0 {
                Text(L("stats.work.stillReading"))
                    .font(.sf(10))
                    .foregroundStyle(Tokens.text4)
                    .padding(.leading, 6)
            }
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                ForEach(AgentWorkRange.allCases, id: \.self) { StatsRangeButton(range: $0, selection: $range) }
            }
        }
    }

    private var figures: some View {
        HStack(alignment: .top, spacing: 8) {
            StatsWorkFigure(value: StatsFormat.duration(summary.clock), label: L("stats.work.time"),
                            detail: L("stats.work.agentTime", StatsFormat.duration(summary.agentTime)))
            StatsWorkFigure(value: StatsFormat.compact(summary.tokens.total), label: L("stats.tokens"),
                            detail: L("stats.work.tokenSplit", StatsFormat.compact(summary.tokens.fresh),
                                      StatsFormat.compact(summary.tokens.cached),
                                      StatsFormat.compact(summary.tokens.output)))
            StatsWorkFigure(value: "+\(StatsFormat.total(summary.linesAdded)) −\(StatsFormat.total(summary.linesRemoved))",
                            label: L("stats.work.lines"),
                            detail: L(summary.files == 1 ? "stats.work.files.one" : "stats.work.files",
                                      StatsFormat.count(summary.files)))
        }
    }

    private var projects: [AgentWorkSummary.Share] {
        let keys = summary.projects.map(\.name)
        return summary.projects.map {
            .init(name: AIActivityProject.label(for: $0.name, among: keys), clock: $0.clock, tokens: $0.tokens)
        }
    }

    private var models: [AgentWorkSummary.Share] {
        summary.models.map { .init(name: StatsFormat.model($0.name), clock: $0.clock, tokens: $0.tokens) }
    }
}

private struct StatsRangeButton: View {
    let range: AgentWorkRange
    @Binding var selection: AgentWorkRange
    @State private var hovering = false

    private var selected: Bool { range == selection }
    private var title: String {
        switch range {
        case .today: L("stats.work.today")
        case .week: L("stats.work.week")
        case .month: L("stats.work.month")
        }
    }

    var body: some View {
        Button { selection = range } label: {
            Text(title)
                .font(.sf(10.5, weight: .semibold))
                .foregroundStyle(selected ? Tokens.text1 : hovering ? Tokens.text2 : Tokens.text3)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(Capsule(style: .continuous).fill(Color.white.opacity(selected ? 0.13 : hovering ? 0.06 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct StatsWorkFigure: View {
    let value: String
    let label: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.statsFigure)
                .foregroundStyle(Tokens.text1)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.sf(11))
                .foregroundStyle(Tokens.text3)
                .lineLimit(1)
            Text(detail)
                .font(.sf(10).monospacedDigit())
                .foregroundStyle(Tokens.text4)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(value). \(detail)")
    }
}

/// Agent time per hour of today, or per day of a longer range. The bar under
/// the pointer is named on the line above the chart, which otherwise says what
/// the tallest one stands for.
private struct StatsWorkBars: View {
    let bars: [AgentWorkSummary.Bar]
    let range: AgentWorkRange
    @State private var hovered: Int?

    private static let height: CGFloat = 52
    private var tallest: Double { bars.map(\.clock).max() ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(caption)
                .font(.sf(10).monospacedDigit())
                .foregroundStyle(Tokens.text4)
                .lineLimit(1)
            GeometryReader { geo in
                let slot = geo.size.width / CGFloat(max(1, bars.count))
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(bars.indices, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(fill(index))
                            .frame(height: barHeight(bars[index].clock))
                            .padding(.horizontal, min(3, slot * 0.14))
                            .frame(width: slot)
                    }
                }
                .frame(height: Self.height, alignment: .bottom)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    var next: Int?
                    if case .active(let point) = phase, slot > 0 {
                        let index = Int(point.x / slot)
                        next = bars.indices.contains(index) ? index : nil
                    }
                    if next != hovered { hovered = next }
                }
            }
            .frame(height: Self.height)
            HStack {
                if let first = bars.first { Text(name(first.start)) }
                Spacer()
                if let last = bars.last { Text(name(last.start)) }
            }
            .font(.sf(9))
            .foregroundStyle(Tokens.text4)
        }
        .onChange(of: range) { hovered = nil }
        .accessibilityElement()
        .accessibilityLabel(L("stats.work.time"))
        .accessibilityValue(bars.filter { $0.clock > 0 }
            .map { "\(name($0.start)): \(StatsFormat.duration($0.clock))" }.joined(separator: ", "))
    }

    private var caption: String {
        if let hovered, bars.indices.contains(hovered) {
            return L("stats.dayTip", name(bars[hovered].start), StatsFormat.duration(bars[hovered].clock))
        }
        guard let busiest = bars.max(by: { $0.clock < $1.clock }), busiest.clock > 0 else { return " " }
        return L("stats.work.busiest", name(busiest.start), StatsFormat.duration(busiest.clock))
    }

    private func name(_ date: Date) -> String {
        range == .today ? StatsFormat.hour(Calendar.current.component(.hour, from: date)) : StatsFormat.day(date)
    }

    private func barHeight(_ clock: Double) -> CGFloat {
        guard tallest > 0, clock > 0 else { return 2 }
        return max(3, Self.height * CGFloat(clock / tallest))
    }

    private func fill(_ index: Int) -> Color {
        guard bars[index].clock > 0 else { return Color.white.opacity(0.075) }
        return Tokens.accent.opacity(hovered == index ? 1 : 0.7)
    }
}

/// Names ranked by agent time, each over a bar measured against the first.
private struct StatsWorkShares: View {
    let title: String
    let shares: [AgentWorkSummary.Share]
    let limit: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.sf(10.5, weight: .semibold))
                .foregroundStyle(Tokens.text3)
            ForEach(Array(shares.prefix(limit).enumerated()), id: \.offset) { _, share in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(share.name)
                            .foregroundStyle(Tokens.text2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(StatsFormat.duration(share.clock))
                            .foregroundStyle(Tokens.text3)
                            .monospacedDigit()
                            .fixedSize()
                    }
                    .font(.sf(11))
                    GeometryReader { geo in
                        Capsule().fill(Tokens.accent.opacity(0.55))
                            .frame(width: max(2, geo.size.width * fraction(share)))
                    }
                    .frame(height: 3)
                }
                .help(L("stats.work.shareTip", StatsFormat.duration(share.clock), StatsFormat.compact(share.tokens)))
                .accessibilityElement()
                .accessibilityLabel("\(share.name): " + L("stats.work.shareTip", StatsFormat.duration(share.clock),
                                                          StatsFormat.compact(share.tokens)))
            }
            if shares.count > limit {
                Text(L("stats.work.more", StatsFormat.count(shares.count - limit)))
                    .font(.sf(10))
                    .foregroundStyle(Tokens.text4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func fraction(_ share: AgentWorkSummary.Share) -> CGFloat {
        guard let most = shares.first?.clock, most > 0 else { return 0 }
        return CGFloat(share.clock / most)
    }
}

extension StatsFormat {
    /// "46h 12m", "12m", "0m": hours and minutes, never a decimal hour.
    static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        guard minutes > 0 else { return seconds > 0 ? "<1m" : "0m" }
        guard minutes >= 60 else { return "\(minutes)m" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "\(count(hours))h" : "\(count(hours))h \(rest)m"
    }

    static func model(_ id: String) -> String {
        if id.lowercased().hasPrefix("claude") { return ClaudeCLIService.shortDisplayName(forResolved: id) }
        return id.hasPrefix("gpt-") ? "GPT-" + id.dropFirst(4) : id
    }
}
