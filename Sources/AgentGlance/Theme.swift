import AgentGlanceCore
import AppKit
import SwiftUI

/// Colors and type: color only where a session needs you, one typeface, titles a step larger
/// than everything around them.
enum Theme {
    /// A session's symbol: black and white until it needs you. White (black in light mode) while
    /// it works, gray once it's done, red for a permission, yellow for a question.
    static func nsColor(_ state: SessionState) -> NSColor {
        switch state {
        case .working: adaptive(dark: hex(0xF2F2F2), light: hex(0x1A1A1C))
        case .permission: adaptive(dark: hex(0xFF5247), light: hex(0xD92D20))
        case .question: adaptive(dark: hex(0xFFD02E), light: hex(0xB87A00))
        case .done, .ended: adaptive(dark: hex(0x77777D), light: hex(0x85858B))
        }
    }

    private static func hex(_ rgb: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }

    /// Row tint for sessions that need you; opaque enough to read over glass on any wallpaper.
    static func tint(_ state: SessionState) -> Color? {
        switch state {
        case .permission: Color(nsColor: .systemRed).opacity(0.16)
        case .question: Color(nsColor: .systemYellow).opacity(0.2)
        default: nil
        }
    }

    // One face and weight. Session titles lead; statuses, previews and meters are smaller and
    // dimmer. Digits are fixed-width so countdowns and percentages don't jitter.
    static let title = systemFont(size: 14, weight: fontWeight)
    static let status = systemFont(size: 12, weight: fontWeight)
    static let fontWeight: CGFloat = 470

    /// The system font at any point on its weight axis (400 is regular, 510 medium), with
    /// fixed-width digits. `Font.Weight` only offers the named steps.
    static func systemFont(size: CGFloat, weight: CGFloat) -> Font {
        let base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        let weightAxis = 0x7767_6874  // 'wght'
        let descriptor = base.fontDescriptor.addingAttributes([.variation: [weightAxis: weight]])
        return Font(NSFont(descriptor: descriptor, size: size) ?? base)
    }

    private static func adaptive(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }

    /// Secondary and tertiary text.
    static let text2 = Color.primary.opacity(0.7)
    static let text3 = Color.primary.opacity(0.6)

    /// Keep text readable even when the window underneath has the opposite appearance.
    static let glassBlur: Double = 6
    static func glassFace(for appearance: NSAppearance) -> NSColor {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? .black.withAlphaComponent(0.6)
            : .white.withAlphaComponent(0.82)
    }
    /// Clear space around the glass inside the window, for its shadow (which reaches 33 pt
    /// below the glass and 23 pt to the sides: less room cuts it off in a hard line).
    static let shadowMargin: CGFloat = 36

    static let rowHeight: CGFloat = 25
    static let iconSize: CGFloat = 16
    static let iconGap: CGFloat = 8
    static let rowLeading: CGFloat = 8
    static let rowTrailing: CGFloat = 9
    /// The compact pill clips to a capsule. Rows sit 4 pt inside the expanded list.
    static let listCornerRadius: CGFloat = 18
    static let listPadding: CGFloat = 4
    static let rowCornerRadius: CGFloat = min(listCornerRadius - listPadding, rowHeight / 2)

    static func sourceName(_ source: Source) -> String {
        switch source {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .cloud: "Cloud sessions"
        case .codexCloud: "Codex Cloud"
        }
    }
}
