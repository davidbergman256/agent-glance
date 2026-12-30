import AgentGlanceCore
import SwiftUI

/// Plan limits at the bottom of the open list. Each window wraps as a complete
/// small meter ("5h ▬▬── 13%"), laid out as a grid so the providers' meters line up in
/// columns. A used-up limit shows a clock and the time to its reset in place of its bar and
/// number ("⟲ 2h 14m", or the weekday when a day or more away). Hover a meter for the exact
/// reset time and, when the last refresh failed, why ("Last refresh failed: HTTP 503").
struct UsageFooter: View {
    let usage: [ProviderUsage]
    /// Why each provider's last live refresh failed (`UsagePoller.failures`).
    var failures: [Source: UsageFailure] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Rectangle()
                .fill(Color.primary.opacity(0.1))
                .frame(height: 0.5)
                .padding(.bottom, 3)
                .padding(.horizontal, 10)
            // Ticks only matter for countdowns; the numbers otherwise change with each poll.
            TimelineView(.periodic(from: .now, by: 15)) { context in
                // Measure the actual labels, values and countdowns. Keep each bar
                // with its label and percentage as the panel narrows.
                ViewThatFits(in: .horizontal) {
                    UsageGrid(usage: usage, failures: failures, now: context.date)
                    UsageGrid(usage: usage, failures: failures, now: context.date, metersPerRow: 2)
                    UsageGrid(usage: usage, failures: failures, now: context.date, metersPerRow: 1)
                }
            }
        }
        .padding(.top, 2)
        .padding(.bottom, 5)
    }
}

private struct UsageGrid: View {
    @Environment(\.colorScheme) private var colorScheme
    let usage: [ProviderUsage]
    let failures: [Source: UsageFailure]
    let now: Date
    var metersPerRow: Int?

    var body: some View {
        let rows = PanelMetrics.usageRows(usage, columns: metersPerRow)
        Grid(alignment: .leading, horizontalSpacing: 4, verticalSpacing: 3) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                GridRow {
                    if let provider = row.heading {
                        let stale = now.timeIntervalSince(provider.fetchedAt) > 600
                        Text(provider.source == .codex ? "Codex" : "Claude")
                            .foregroundStyle(Theme.text3)
                            .padding(.trailing, 6)
                            .help(Self.joined(stale ? "As of \(provider.fetchedAt.formatted(date: .omitted, time: .shortened))" : "",
                                              failures[provider.source]?.hoverText))
                    } else {
                        Color.clear.frame(width: 0, height: 0)
                    }
                    ForEach(row.meters.indices, id: \.self) { column in
                        let meter = row.meters[column]
                        let shared = row.heading.map { $0.source != meter.provider.source } ?? false
                        meterCells(meter, shared: shared, first: column == 0)
                    }
                }
            }
        }
        .font(Theme.status)
        .fixedSize()
        .padding(.horizontal, 10)
    }

    /// Three grid cells per window: label, bar, value. The value column is trailing-aligned so
    /// "6%" and "17%" end at the same place.
    @ViewBuilder
    private func meterCells(_ meter: PanelMetrics.UsageRow.Meter, shared: Bool, first: Bool) -> some View {
        let window = meter.window
        let prefix = shared ? "Claude · " : ""
        let stale = now.timeIntervalSince(meter.provider.fetchedAt) > 600
        let tip = Self.joined(prefix + help(window),
                              stale ? "As of \(meter.provider.fetchedAt.formatted(date: .omitted, time: .shortened))" : "",
                              failures[meter.provider.source]?.hoverText)
        Text(window.label)
            .lineLimit(1)
            .frame(maxWidth: metersPerRow == 1 ? 62 : nil, alignment: .leading)
            // Space only between meters. The final percent ends at the grid edge,
            // so ViewThatFits measures the same inset on both sides.
            .padding(.leading, first ? 0 : 8)
            .accessibilityLabel(prefix + window.label)
            .foregroundStyle(Theme.text2)
            .help(tip)
        if let reset = exhaustedReset(window) {
            // A used-up limit: a clock and the time until it resets, in the slots of the bar
            // and the number (they span both, so no column moves and nothing else is shown).
            HStack(spacing: 3) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 10.5, weight: .medium))
                Text(UsageLimits.countdownText(to: reset, now: now))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .foregroundStyle(critical)
            .gridCellColumns(2)
            .gridCellAnchor(.leading)
            .help(tip)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(prefix + "\(window.label) limit reached, resets \(UsageLimits.resetText(reset))")
        } else {
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule().fill(color(window))
                    .frame(width: max(2, barWidth * min(window.percent(at: now), 100) / 100))
            }
            .frame(width: barWidth, height: 4)
            .help(tip)
            Text("\(Int(window.percent(at: now).rounded()))%")
                .foregroundStyle(window.percent(at: now) >= 75 ? color(window) : .primary)
                .monospacedDigit()
                .gridColumnAlignment(.trailing)
                .help(tip)
        }
    }

    private let barWidth: CGFloat = 30

    private func exhaustedReset(_ window: UsageWindow) -> Date? {
        window.isExhausted(at: now) ? window.resetsAt : nil
    }

    // The bright system orange and red are hard to read on white glass.
    private var critical: Color {
        colorScheme == .light ? Color(red: 0.71, green: 0.09, blue: 0.12) : Color(nsColor: .systemRed)
    }
    private var warning: Color {
        colorScheme == .light ? Color(red: 0.58, green: 0.28, blue: 0.01) : Color(nsColor: .systemOrange)
    }

    /// Claude's own meter turns warning at 75% and critical at 90%.
    private func color(_ window: UsageWindow) -> Color {
        let percent = window.percent(at: now)
        return percent >= 90 ? critical
            : percent >= 75 ? warning
            : Color.primary.opacity(0.55)
    }

    /// Hover lines, skipping empty ones.
    static func joined(_ lines: String?...) -> String {
        lines.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func help(_ window: UsageWindow) -> String {
        guard let reset = window.resetsAt else { return "" }
        let used = window.isExhausted(at: now) ? "limit reached" : "\(Int(window.percent(at: now).rounded()))% used"
        return "\(window.label): \(used) · resets \(UsageLimits.resetText(reset))"
    }
}
