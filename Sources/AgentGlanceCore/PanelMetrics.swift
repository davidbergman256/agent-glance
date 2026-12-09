/// The open list's adjustable width. Only the width can be dragged: the height always fits
/// every session.
public enum PanelMetrics {
    public static let defaultWidth: Double = 330
    public static let minWidth: Double = 260
    public static let maxWidth: Double = 640
    /// The status column is fixed at `statusMaxWidth` once the list is wide enough; the title
    /// takes the rest, so widening the list only lengthens titles (statuses are mostly short,
    /// like "Done"). In a narrow list the status gives up some room so titles stay readable.
    public static let statusMaxWidth: Double = 120
    static let narrowStatusShare: Double = 0.35

    public static func statusWidth(listWidth: Double) -> Double {
        min(statusMaxWidth, (listWidth * narrowStatusShare).rounded())
    }

    public static func clampedWidth(_ width: Double) -> Double {
        min(max(width, minWidth), maxWidth)
    }

}
