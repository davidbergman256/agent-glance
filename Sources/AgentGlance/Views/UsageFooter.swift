import AgentGlanceCore
import SwiftUI

/// Plan limits at the bottom of the open list, after each app's logo: on one line when they
/// fit, else a line per app. Each window wraps as a whole ("5h 13%"). A used-up limit shows a
/// clock and the time to its reset in place of its number ("⟲ 2h 14m", or the weekday when a day
/// or more away). Hover a meter for the exact reset time and, when the last refresh failed, why
/// ("Last refresh failed: HTTP 503").
struct UsageFooter: View {
    let usage: [ProviderUsage]
    /// Why each provider's last live refresh failed (`UsagePoller.failures`).
    var failures: [Source: UsageFailure] = [:]

    var body: some View {
        // Ticks only matter for countdowns; the numbers otherwise change with each poll.
        TimelineView(.periodic(from: .now, by: 15)) { context in
            // Measure the actual labels, values and countdowns. Keep each
            // label with its percentage as the panel narrows.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    ForEach(usage, id: \.source) { provider in
                        if provider.source != usage.first?.source { Spacer(minLength: 14) }
                        UsageMeters(usage: [provider], failures: failures, now: context.date)
                    }
                }
                UsageMeters(usage: usage, failures: failures, now: context.date)
                UsageMeters(usage: usage, failures: failures, now: context.date, metersPerRow: 2)
                UsageMeters(usage: usage, failures: failures, now: context.date, metersPerRow: 1)
            }
        }
        .padding(.leading, Theme.rowLeading)
        .padding(.trailing, Theme.rowTrailing)
        .padding(.top, 5)
        .padding(.bottom, 6)
    }
}

private struct UsageMeters: View {
    @Environment(\.colorScheme) private var colorScheme
    let usage: [ProviderUsage]
    let failures: [Source: UsageFailure]
    let now: Date
    var metersPerRow: Int?

    var body: some View {
        let rows = PanelMetrics.usageRows(usage, columns: metersPerRow)
        VStack(alignment: .leading, spacing: 3) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                HStack(spacing: 4) {
                    if let provider = row.heading {
                        let stale = now.timeIntervalSince(provider.fetchedAt) > 600
                        AppMark(source: provider.source, color: .secondaryLabelColor)
                            .frame(width: 12, height: 12)
                            .frame(width: Theme.iconSize)
                            .padding(.trailing, Theme.iconGap - 4)
                            .accessibilityElement()
                            .accessibilityLabel(provider.source.isCodex ? "Codex usage" : "Claude usage")
                            .help(Self.joined(stale ? "As of \(provider.fetchedAt.formatted(date: .omitted, time: .shortened))" : "",
                                              failures[provider.source]?.hoverText))
                    } else {
                        Color.clear.frame(width: Theme.iconSize + Theme.iconGap - 4, height: 0)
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
    }

    /// A window's label and how much of it is used.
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
            .padding(.leading, first ? 0 : 7)  // space only between meters
            .accessibilityLabel(prefix + window.label)
            .foregroundStyle(Theme.text2)
            .help(tip)
        if let reset = exhaustedReset(window) {
            // A used-up limit: a clock and the time until it resets in place of the number.
            HStack(spacing: 3) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 10.5, weight: .medium))
                Text(UsageLimits.countdownText(to: reset, now: now))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .foregroundStyle(critical)
            .help(tip)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(prefix + "\(window.label) limit reached, resets \(UsageLimits.resetText(reset))")
        } else {
            Text("\(Int(window.percent(at: now).rounded()))%")
                .foregroundStyle(window.percent(at: now) >= 75 ? color(window) : .primary)
                .monospacedDigit()
                .help(tip)
        }
    }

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
