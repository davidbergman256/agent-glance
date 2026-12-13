import AgentGlanceCore
import SwiftUI

/// Plan limits at the bottom of the open list: one line per provider, each window as a
/// small meter ("5h ▬▬── 13%"), laid out as a grid so the providers' meters line up in
/// columns. A used-up limit shows a countdown to its reset in place of its bar ("2h 14m", or
/// the weekday when it is a day or more away). Hover a meter for the exact reset time.
struct UsageFooter: View {
    let usage: [ProviderUsage]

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
                    UsageGrid(usage: usage, bars: true, now: context.date)
                    UsageGrid(usage: usage, bars: false, now: context.date)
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
    let bars: Bool
    let now: Date

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 4, verticalSpacing: 3) {
            ForEach(usage, id: \.source) { provider in
                // Older than 10 minutes (for example Codex numbers from its last session log).
                let stale = now.timeIntervalSince(provider.fetchedAt) > 600
                GridRow {
                    Text(provider.source == .codex ? "Codex" : "Claude")
                        .font(Theme.heading)
                        .foregroundStyle(.tertiary)
                        .padding(.trailing, 6)
                        .opacity(stale ? 0.6 : 1)
                        .help(stale ? "As of \(provider.fetchedAt.formatted(date: .omitted, time: .shortened))" : "")
                    ForEach(Array(provider.windows.enumerated()), id: \.offset) { _, window in
                        meterCells(window, dim: stale)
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
    private func meterCells(_ window: UsageWindow, dim: Bool) -> some View {
        let tip = help(window)
        let opacity = dim ? 0.6 : 1
        Text(window.label)
            .foregroundStyle(.secondary)
            .opacity(opacity)
            .help(tip)
        if bars {
            if let reset = exhaustedReset(window) {
                // A used-up limit: the countdown takes the bar's place at the bar's width, so
                // no column moves.
                Text(UsageLimits.countdownText(to: reset, now: now))
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: Self.barWidth, alignment: .leading)
                    .opacity(opacity)
                    .help(tip)
                    .accessibilityLabel("\(window.label) limit reached, resets \(UsageLimits.resetText(reset))")
            } else {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(color(window))
                        .frame(width: max(2, Self.barWidth * min(window.percent(at: now), 100) / 100))
                }
                .frame(width: Self.barWidth, height: 4)
                .opacity(opacity)
                .help(tip)
            }
        }
        value(window)
            .gridColumnAlignment(.trailing)
            .padding(.trailing, 8)
            .opacity(opacity)
            .help(tip)
    }

    /// Wide enough for the longest countdown ("12h 59m" scaled a little; usually "2h 14m").
    static let barWidth: CGFloat = 40

    private func exhaustedReset(_ window: UsageWindow) -> Date? {
        window.isExhausted(at: now) ? window.resetsAt : nil
    }

    @ViewBuilder
    private func value(_ window: UsageWindow) -> some View {
        if !bars, let reset = exhaustedReset(window) {
            // Numbers-only layout (narrow list): the countdown stands in for the number.
            Text(UsageLimits.countdownText(to: reset, now: now))
                .foregroundStyle(Color(nsColor: .systemRed))
                .monospacedDigit()
                .accessibilityLabel("\(window.label) limit reached, resets \(UsageLimits.resetText(reset))")
        } else {
            Text("\(Int(window.percent(at: now).rounded()))%")
                .foregroundStyle(window.percent(at: now) >= 75 ? color(window) : .primary)
                .monospacedDigit()
        }
    }

    /// Claude's own meter turns warning at 75% and critical at 90%.
    private func color(_ window: UsageWindow) -> Color {
        let percent = window.percent(at: now)
        return percent >= 90 ? Color(nsColor: .systemRed)
            : percent >= 75 ? Color(nsColor: .systemOrange)
            : Color.primary.opacity(0.55)
    }

    private func help(_ window: UsageWindow) -> String {
        guard let reset = window.resetsAt else { return "" }
        let used = window.isExhausted(at: now) ? "limit reached" : "\(Int(window.percent(at: now).rounded()))% used"
        return "\(window.label): \(used) · resets \(UsageLimits.resetText(reset))"
    }
}
