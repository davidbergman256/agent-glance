import Foundation

/// A release version such as `1.2.3`, compared number by number, for the update check against
/// GitHub release tags (`v1.2.3`). Missing trailing parts count as 0 (`1.2` == `1.2.0`), and a
/// pre-release or build suffix (`-beta.1`, `+abc`) is ignored by `==` and `<`, so a tag can't
/// outrank the release it precedes by sorting as text. `isPrerelease` remembers a `-` suffix,
/// so the update check can still offer `1.2.3` to someone running `1.2.3-beta.1`.
public struct AppVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    /// The numbers as written, e.g. `[1, 2, 3]`.
    public let components: [Int]
    /// The version had a pre-release suffix (`1.2.3-beta.1`); build metadata (`+abc`) doesn't count.
    public let isPrerelease: Bool

    /// Nil for anything that isn't dot-separated non-negative numbers after an optional `v`.
    public init?(_ string: String) {
        var s = Substring(string.trimmingCharacters(in: .whitespacesAndNewlines))
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        var prerelease = false
        if let cut = s.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            prerelease = s[cut] == "-"
            s = s[..<cut]
        }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber), let n = Int(part) else {
                return nil
            }
            numbers.append(n)
        }
        guard !numbers.isEmpty else { return nil }
        components = numbers
        isPrerelease = prerelease
    }

    public init(_ components: [Int], isPrerelease: Bool = false) {
        self.components = components
        self.isPrerelease = isPrerelease
    }

    /// The bundle's `CFBundleShortVersionString`, nil when absent or unparseable (`swift run`).
    public init?(bundle: Bundle) {
        guard let s = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return nil }
        self.init(s)
    }

    public var description: String { components.map(String.init).joined(separator: ".") }

    /// Components without trailing zeros, so equality and hashing agree with `<`.
    private var significant: ArraySlice<Int> {
        var c = components[...]
        while c.last == 0 { c = c.dropLast() }
        return c
    }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        let n = max(a.components.count, b.components.count)
        for i in 0..<n {
            let x = i < a.components.count ? a.components[i] : 0
            let y = i < b.components.count ? b.components[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    public static func == (a: AppVersion, b: AppVersion) -> Bool { a.significant == b.significant }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(Array(significant))
    }
}
