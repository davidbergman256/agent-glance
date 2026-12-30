import AgentGlanceCore
import AppKit
import SwiftUI

/// Colors and type: Apple system colors at full strength, one typeface at one size.
enum Theme {
    static func nsColor(_ state: SessionState) -> NSColor {
        switch state {
        case .working: .systemBlue
        case .permission: .systemRed
        case .question: .systemYellow
        case .done: .systemGreen
        case .ended: .systemGray
        }
    }

    static func color(_ state: SessionState) -> Color { Color(nsColor: nsColor(state)) }

    /// Row tint for sessions that need you; opaque enough to read over glass on any wallpaper.
    static func tint(_ state: SessionState) -> Color? {
        switch state {
        case .permission: Color(nsColor: .systemRed).opacity(0.16)
        case .question: Color(nsColor: .systemYellow).opacity(0.2)
        default: nil
        }
    }

    // One face, one size, one weight for every line of text. Hierarchy comes from opacity
    // alone. Digits are fixed-width so countdowns and percentages don't jitter.
    static let text = systemFont(size: fontSize, weight: fontWeight)
    static let fontSize: CGFloat = 14
    static let fontWeight: CGFloat = 470

    /// The system font at any point on its weight axis (400 is regular, 510 medium), with
    /// fixed-width digits. `Font.Weight` only offers the named steps.
    static func systemFont(size: CGFloat, weight: CGFloat) -> Font {
        let base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        let weightAxis = 0x7767_6874  // 'wght'
        let descriptor = base.fontDescriptor.addingAttributes([.variation: [weightAxis: weight]])
        return Font(NSFont(descriptor: descriptor, size: size) ?? base)
    }
    static let title = text
    static let status = text

    /// Text of a provider's sessions: the label color with a hint of Claude's orange, or of a
    /// clear sky blue for Codex. Close enough to white (or black) to read as plainly.
    static func ink(_ source: Source) -> Color { source.isCodex ? codexInk : claudeInk }
    private static let claudeInk = ink(dark: (1.0, 0.84, 0.76), light: (0.42, 0.17, 0.08))
    private static let codexInk = ink(dark: (0.74, 0.87, 1.0), light: (0.05, 0.23, 0.46))

    private static func ink(dark: (CGFloat, CGFloat, CGFloat), light: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: adaptive(dark: NSColor(srgbRed: dark.0, green: dark.1, blue: dark.2, alpha: 1),
                                light: NSColor(srgbRed: light.0, green: light.1, blue: light.2, alpha: 1)))
    }

    private static func adaptive(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }

    /// The state color for an icon's thin strokes: yellow is too faint for them on light glass.
    static func iconColor(_ state: SessionState) -> NSColor {
        state == .question
            ? adaptive(dark: nsColor(state), light: NSColor(srgbRed: 0.75, green: 0.52, blue: 0, alpha: 1)) : nsColor(state)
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

    static let rowHeight: CGFloat = 23
    static let iconSize: CGFloat = 16
    static let iconStroke: CGFloat = 1.5
    static let iconGap: CGFloat = 7
    static let rowLeading: CGFloat = 7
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
