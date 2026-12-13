import Foundation

/// ISO 8601 timestamps as the agents and APIs write them, with or without a fraction of a
/// second (microsecond fractions included). Format styles are values, so one is shared
/// across threads: about 100× cheaper than building a formatter per transcript line.
public enum ISODate {
    static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    static let whole = Date.ISO8601FormatStyle()

    public static func parse(_ s: String) -> Date? {
        (try? fractional.parse(s)) ?? (try? whole.parse(s))
    }
}
