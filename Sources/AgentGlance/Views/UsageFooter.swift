import AgentGlanceCore
import SwiftUI

/// Plan limits at the bottom of the open list: one line per provider, each window as a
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
            // Ticks only matter for countdowns; the numbers otherwise change with each poll.
            TimelineView(.periodic(from: .now, by: 15)) { context in
                // Bars when they fit; numbers alone in a narrow list.
                ViewThatFits(in: .horizontal) {
                    UsageGrid(usage: usage, failures: failures, bars: true, now: context.date)
                    UsageGrid(usage: usage, failures: failures, bars: false, now: context.date)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 2)
        .padding(.bottom, 5)
    }
}

private struct UsageGrid: View {
    let usage: [ProviderUsage]
    let failures: [Source: UsageFailure]
    let bars: Bool
    let now: Date

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 4, verticalSpacing: 3) {
            ForEach(usage, id: \.source) { provider in
                // Older than 10 minutes (for example Codex numbers from its last session log).
                let stale = now.timeIntervalSince(provider.fetchedAt) > 600
                let failure = failures[provider.source]
                GridRow {
                    Text(provider.source == .codex ? "Codex" : "Claude")
                        .font(Theme.heading)
                        .foregroundStyle(Theme.text3)
                        .padding(.trailing, 6)
                        .opacity(stale ? 0.6 : 1)
                        .help(Self.joined(stale ? "As of \(provider.fetchedAt.formatted(date: .omitted, time: .shortened))" : "",
                                          failure?.hoverText))
                    ForEach(Array(provider.windows.enumerated()), id: \.offset) { _, window in
                        meterCells(window, dim: stale, failure: failure)
                    }
                }
            }
        }
        .font(Theme.status)
        .fixedSize()
    }

    /// Three grid cells per window: label, bar, value. The value column is trailing-aligned so
    /// "6%" and "17%" end at the same place.
    @ViewBuilder
    private func meterCells(_ window: UsageWindow, dim: Bool, failure: UsageFailure?) -> some View {
        let tip = Self.joined(help(window), failure?.hoverText)
        let opacity = dim ? 0.6 : 1
        Text(window.label)
            .foregroundStyle(Theme.text2)
            .opacity(opacity)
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
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(Color(nsColor: .systemRed))
            .padding(.trailing, 8)
            .gridCellColumns(bars ? 2 : 1)
            .gridCellAnchor(.leading)
            .opacity(opacity)
            .help(tip)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(window.label) limit reached, resets \(UsageLimits.resetText(reset))")
        } else {
            if bars {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(color(window))
                        .frame(width: max(2, Self.barWidth * min(window.percent(at: now), 100) / 100))
                }
                .frame(width: Self.barWidth, height: 4)
                .opacity(opacity)
                .help(tip)
            }
            Text("\(Int(window.percent(at: now).rounded()))%")
                .foregroundStyle(window.percent(at: now) >= 75 ? color(window) : .primary)
                .monospacedDigit()
                .gridColumnAlignment(.trailing)
                .padding(.trailing, 8)
                .opacity(opacity)
                .help(tip)
        }
    }

    static let barWidth: CGFloat = 30

    private func exhaustedReset(_ window: UsageWindow) -> Date? {
        window.isExhausted(at: now) ? window.resetsAt : nil
    }

    /// Claude's own meter turns warning at 75% and critical at 90%.
    private func color(_ window: UsageWindow) -> Color {
        let percent = window.percent(at: now)
        return percent >= 90 ? Color(nsColor: .systemRed)
            : percent >= 75 ? Color(nsColor: .systemOrange)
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
