/// The open list's adjustable width. Only the width can be dragged: the height always fits
/// every session.
public enum PanelMetrics {
    public static let defaultWidth: Double = 300
    public static let minWidth: Double = 230
    public static let maxWidth: Double = 640
    /// The status column is fixed at `statusMaxWidth` once the list is wide enough; the title
    /// takes the rest, so widening the list only lengthens titles (statuses are mostly short,
    /// like "Done"). In a narrow list the status gives up some room so titles stay readable.
    public static let statusMaxWidth: Double = 120
    static let narrowStatusShare: Double = 0.35

    public static func statusWidth(listWidth: Double) -> Double {
        min(statusMaxWidth, (listWidth * narrowStatusShare).rounded())
    }

    /// Old widths included a 22 pt microphone button and an 8 pt gap. A drag
    /// saves the new width separately so reopening never subtracts the gap twice.
    public static func restoredWidth(saved: Double, legacy: Double) -> Double {
        if saved > 0 { return clampedWidth(saved) }
        return legacy > 0 ? clampedWidth(legacy - 30) : defaultWidth
    }

    public static func clampedWidth(_ width: Double) -> Double {
        min(max(width, minWidth), maxWidth)
    }

    public struct UsageRow {
        public let heading: ProviderUsage?
        public var meters: [Meter]

        public struct Meter {
            public let provider: ProviderUsage
            public let window: UsageWindow
        }
    }

    /// Only the visual position changes when a Claude model shares the Codex row.
    /// Its refresh time, reset countdown and failure message still belong to Claude.
    public static func usageRows(_ usage: [ProviderUsage], columns: Int?) -> [UsageRow] {
        var rows: [UsageRow] = []
        for provider in usage {
            let windows = provider.windows
            let count = max(1, columns ?? windows.count)
            for start in stride(from: 0, to: windows.count, by: count) {
                let meters = windows[start...].prefix(count).map { UsageRow.Meter(provider: provider, window: $0) }
                rows.append(UsageRow(heading: start == 0 ? provider : nil, meters: meters))
            }
        }
        // Two Claude limits plus one model, with room beside Codex's only meter.
        if columns == 2, rows.count == 3, rows[0].heading?.source == .claude,
           rows[1].heading == nil, rows[1].meters.count == 1,
           rows[2].heading?.source == .codex, rows[2].meters.count == 1 {
            let overflow = rows.remove(at: 1)
            rows[1].meters.append(contentsOf: overflow.meters)
        }
        return rows
    }
}
