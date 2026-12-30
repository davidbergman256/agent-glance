import AgentGlanceCore
import AppKit
import SwiftUI

/// The mark in front of a session: the laptop or cloud its own app uses for local and cloud
/// sessions, in the color of its state. A working one pulses its opacity with a Core Animation
/// layer animation: it runs in the window server (no per-frame work in the app) and can't leak
/// into layout. A halted session (stopped on a usage limit or an error) is gray: nothing is
/// running there, but it didn't finish either.
struct SessionIcon: View {
    let source: Source
    let state: SessionState
    var halted = false
    @Environment(\.isMeasuringCopy) private var measuring

    var body: some View {
        IconLayerView(source: source, color: halted ? .secondaryLabelColor : Theme.iconColor(state),
                      pulsing: state == .working && !measuring)
            .frame(width: Theme.iconSize, height: Theme.iconSize)
            .accessibilityHidden(true)
    }
}

/// The gray dot of an empty list.
struct EmptyDot: View {
    var body: some View {
        Circle().fill(Color(nsColor: .tertiaryLabelColor))
            .frame(width: 9, height: 9)
            .accessibilityHidden(true)
    }
}

/// The four marks, drawn here as strokes in a unit square (y down) after the ones in the
/// Claude and ChatGPT apps.
@MainActor
enum SessionMark {
    static func path(_ source: Source) -> CGPath {
        switch source {
        case .claude: claudeLaptop
        case .cloud: claudeCloud
        case .codex: codexLaptop
        case .codexCloud: codexCloud
        }
    }

    /// A tall rounded screen over a shallow tray.
    private static let claudeLaptop = draw(units: 960) { p in
        p.move(to: CGPoint(x: 222, y: 594))
        p.addLine(to: CGPoint(x: 222, y: 310))
        p.addArc(tangent1End: CGPoint(x: 222, y: 198), tangent2End: CGPoint(x: 334, y: 198), radius: 88)
        p.addArc(tangent1End: CGPoint(x: 738, y: 198), tangent2End: CGPoint(x: 738, y: 310), radius: 88)
        p.addLine(to: CGPoint(x: 738, y: 594))
        p.move(to: CGPoint(x: 126, y: 594))
        p.addLine(to: CGPoint(x: 834, y: 594))
        p.addArc(tangent1End: CGPoint(x: 834, y: 762), tangent2End: CGPoint(x: 700, y: 762), radius: 96)
        p.addArc(tangent1End: CGPoint(x: 126, y: 762), tangent2End: CGPoint(x: 126, y: 594), radius: 96)
        p.closeSubpath()
    }

    /// Three round lobes, the middle one highest.
    private static let claudeCloud = draw(units: 960) { p in
        arc(p, x: 304, y: 534, r: 180, from: 90, to: 269)
        arc(p, x: 478, y: 374, r: 178, from: 187, to: 379)
        arc(p, x: 690, y: 571, r: 143, from: 255, to: 450)
        p.closeSubpath()
    }

    /// A wide screen on a base with a notch.
    private static let codexLaptop = draw(units: 21) { p in
        p.move(to: CGPoint(x: 3.1, y: 13.7))
        p.addLine(to: CGPoint(x: 3.1, y: 7))
        p.addArc(tangent1End: CGPoint(x: 3.1, y: 4.1), tangent2End: CGPoint(x: 6, y: 4.1), radius: 2.1)
        p.addArc(tangent1End: CGPoint(x: 18.1, y: 4.1), tangent2End: CGPoint(x: 18.1, y: 7), radius: 2.1)
        p.addLine(to: CGPoint(x: 18.1, y: 13.7))
        p.move(to: CGPoint(x: 2.26, y: 13.7))
        for (x, y) in [(8.0, 13.7), (8.9, 14.15), (12.3, 14.15), (13.2, 13.7), (18.94, 13.7)] { p.addLine(to: CGPoint(x: x, y: y)) }
        p.addArc(tangent1End: CGPoint(x: 18.94, y: 16.6), tangent2End: CGPoint(x: 16, y: 16.6), radius: 1.67)
        p.addArc(tangent1End: CGPoint(x: 2.26, y: 16.6), tangent2End: CGPoint(x: 2.26, y: 13.7), radius: 1.67)
        p.closeSubpath()
    }

    /// A flatter cloud with one large lobe.
    private static let codexCloud = draw(units: 16) { p in
        arc(p, x: 4.67, y: 8.66, r: 3.33, from: 90, to: 258)
        arc(p, x: 8, y: 6.7, r: 4.04, from: 199, to: 356)
        arc(p, x: 12, y: 9.34, r: 2.66, from: 270, to: 450)
        p.closeSubpath()
    }

    private static func draw(units: CGFloat, _ body: (CGMutablePath) -> Void) -> CGPath {
        let path = CGMutablePath()
        body(path)
        var scale = CGAffineTransform(scaleX: 1 / units, y: 1 / units)
        return path.copy(using: &scale) ?? path
    }

    /// Clockwise as seen on screen (y down), angles in degrees from the right.
    private static func arc(_ p: CGMutablePath, x: CGFloat, y: CGFloat, r: CGFloat, from: CGFloat, to: CGFloat) {
        p.addArc(center: CGPoint(x: x, y: y), radius: r, startAngle: from * .pi / 180, endAngle: to * .pi / 180, clockwise: false)
    }
}

private struct IconLayerView: NSViewRepresentable {
    let source: Source
    let color: NSColor
    let pulsing: Bool

    func makeNSView(context: Context) -> IconNSView { IconNSView() }

    func updateNSView(_ view: IconNSView, context: Context) {
        view.update(source: source, color: color, pulsing: pulsing)
    }
}

final class IconNSView: NSView {
    private static let pulseKey = "pulse"
    private let shape = CAShapeLayer()
    private var source: Source = .claude
    private var color: NSColor = .clear

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        shape.fillColor = nil
        shape.lineWidth = Theme.iconStroke
        shape.lineCap = .round
        shape.lineJoin = .round
        shape.actions = ["path": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(shape)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // The layer stores a resolved CGColor even when the session state hasn't changed.
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        shape.contentsScale = window?.backingScaleFactor ?? 2
    }

    override func layout() {
        super.layout()
        redraw()
    }

    /// Resolves the (dynamic) system color for the current light or dark appearance.
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { shape.strokeColor = color.cgColor }
    }

    private func redraw() {
        shape.frame = bounds
        var scale = CGAffineTransform(scaleX: bounds.width, y: bounds.height)
        shape.path = SessionMark.path(source).copy(using: &scale)
    }

    func update(source: Source, color: NSColor, pulsing: Bool) {
        if source != self.source {
            self.source = source
            redraw()
        }
        self.color = color
        needsDisplay = true
        let running = shape.animation(forKey: Self.pulseKey) != nil
        if pulsing, !running {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.65
            pulse.duration = 1.6
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.isRemovedOnCompletion = false
            shape.add(pulse, forKey: Self.pulseKey)
        } else if !pulsing, running {
            shape.removeAnimation(forKey: Self.pulseKey)
        }
    }
}

private struct MeasuringCopyKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True inside the invisible copy of the list used only to size the window: no animations there.
    var isMeasuringCopy: Bool {
        get { self[MeasuringCopyKey.self] }
        set { self[MeasuringCopyKey.self] = newValue }
    }
}
