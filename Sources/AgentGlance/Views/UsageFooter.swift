import AgentGlanceCore
import SwiftUI

/// Plan limits at the bottom of the open list: one line per provider, each window as a
/// small meter ("5h ▬▬── 13%"). Hover a meter for when it resets.
struct UsageFooter: View {
    let usage: [ProviderUsage]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Rectangle()
                .fill(Color.primary.opacity(0.1))
                .frame(height: 0.5)
                .padding(.bottom, 3)
            ForEach(usage, id: \.source) { provider in
                UsageLine(provider: provider)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 2)
        .padding(.bottom, 5)
    }
}

private struct UsageLine: View {
    let provider: ProviderUsage
    /// Older than 10 minutes (for example Codex numbers from its last session log).
    private var stale: Bool { Date().timeIntervalSince(provider.fetchedAt) > 600 }

    var body: some View {
        HStack(spacing: 10) {
            Text(provider.source == .codex ? "Codex" : "Claude")
                .font(Theme.heading)
                .foregroundStyle(.tertiary)
                .frame(width: 46, alignment: .leading)
            // Bars when they fit; numbers alone in a narrow list.
            ViewThatFits(in: .horizontal) {
                meters(bars: true)
                meters(bars: false)
            }
            Spacer(minLength: 0)
        }
        .opacity(stale ? 0.6 : 1)
        .help(stale ? "As of \(provider.fetchedAt.formatted(date: .omitted, time: .shortened))" : "")
    }

    private func meters(bars: Bool) -> some View {
        HStack(spacing: 10) {
            ForEach(Array(provider.windows.enumerated()), id: \.offset) { _, window in
                UsageMeter(window: window, bar: bars)
            }
        }
        .fixedSize()
    }
}

private struct UsageMeter: View {
    let window: UsageWindow
    let bar: Bool

    /// Claude's own meter turns warning at 75% and critical at 90%.
    private var color: Color {
        window.percent >= 90 ? Color(nsColor: .systemRed)
            : window.percent >= 75 ? Color(nsColor: .systemOrange)
            : Color.primary.opacity(0.55)
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(window.label)
                .foregroundStyle(.secondary)
            if bar {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(color)
                        .frame(width: max(2, 30 * min(window.percent, 100) / 100))
                }
                .frame(width: 30, height: 4)
            }
            Text("\(Int(window.percent.rounded()))%")
                .foregroundStyle(window.percent >= 75 ? color : .primary)
                .monospacedDigit()
        }
        .font(Theme.status)
        .help(window.resetsAt.map { "\(window.label): \(Int(window.percent.rounded()))% used · resets \(UsageLimits.resetText($0))" } ?? "")
        .accessibilityElement(children: .combine)
    }
}
