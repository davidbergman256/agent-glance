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
    /// Between regular and medium: light text on dark glass reads thinner than its weight, so
    /// regular looks weak and medium looks heavy.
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
    static let heading = text

    /// Secondary and tertiary text.
    static let text2 = Color.primary.opacity(0.7)
    static let text3 = Color.primary.opacity(0.5)

    /// The glass (see `GlassBodyView`): the blur under it, and how dark its face is.
    static let glassBlur: Double = 6
    static let glassFace: Double = 0.6
    /// Clear space around the glass inside the window, for its shadow (which reaches 33 pt
    /// below the glass and 23 pt to the sides: less room cuts it off in a hard line).
    static let shadowMargin: CGFloat = 36

    static let rowHeight: CGFloat = 24
    static let dotSize: CGFloat = 9
    /// The pill is a capsule about 34 pt tall, so its corners are ~17 pt. The list uses the
    /// same radius so expanding reads as one shape growing; rows sit 4 pt inside, concentric.
    static let listCornerRadius: CGFloat = 18
    static let listPadding: CGFloat = 4
    static let rowCornerRadius: CGFloat = min(listCornerRadius - listPadding, rowHeight / 2)

    static func sourceName(_ source: Source) -> String {
        switch source {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .cloud: "Claude Code · Cloud"
        }
    }
}
