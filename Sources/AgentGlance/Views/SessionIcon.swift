import AgentGlanceCore
import AppKit
import SwiftUI

/// The mark in front of a session: its app's logo (Claude's burst, Codex's blossom) in the
/// color of its state. A working one pulses its opacity with a Core Animation layer animation:
/// it runs in the window server (no per-frame work in the app) and can't leak into layout. A
/// halted session (stopped on a usage limit or an error) is gray: nothing is running there, but
/// it didn't finish either.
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

/// An app's logo in one flat color, for the usage meters.
struct AppMark: View {
    let source: Source
    let color: NSColor

    var body: some View {
        IconLayerView(source: source, color: color, pulsing: false)
            .accessibilityHidden(true)
    }
}

/// The two logos as filled shapes in a unit square (y down), drawn here after the apps' own.
@MainActor
enum SessionMark {
    static func path(_ source: Source) -> CGPath { source.isCodex ? codex : claude }

    /// Twelve rays, uneven in angle and length like Claude's.
    private static let claude: CGPath = {
        let rays: [(angle: CGFloat, length: CGFloat)] = [
            (14, 0.98), (42, 1), (60, 0.96), (94, 0.96), (122, 0.97), (146, 0.92),
            (182, 0.96), (216, 0.99), (244, 1.04), (280, 0.96), (312, 1), (352, 0.97),
        ]
        let width: CGFloat = 0.088, reach: CGFloat = 0.48
        let lines = CGMutablePath()
        for ray in rays {
            let a = ray.angle * .pi / 180, r = ray.length * reach - width / 2
            lines.move(to: CGPoint(x: 0.5, y: 0.5))
            lines.addLine(to: CGPoint(x: 0.5 + r * cos(a), y: 0.5 + r * sin(a)))
        }
        return lines.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1).normalized()
    }()

    /// Six round petals with a `>_` prompt cut out.
    private static let codex: CGPath = {
        let petals: [(x: CGFloat, y: CGFloat)] = [(470, 355), (628, 395), (669, 550), (553, 668), (396, 628), (355, 472)]
        let blossom = CGMutablePath()
        for p in petals { blossom.addEllipse(in: CGRect(x: p.x - 150, y: p.y - 150, width: 300, height: 300)) }
        blossom.addRect(CGRect(x: 440, y: 440, width: 144, height: 144))
        let prompt = CGMutablePath()
        prompt.move(to: CGPoint(x: 374, y: 425))
        prompt.addLine(to: CGPoint(x: 424, y: 512))
        prompt.addLine(to: CGPoint(x: 374, y: 599))
        prompt.move(to: CGPoint(x: 530, y: 599))
        prompt.addLine(to: CGPoint(x: 652, y: 599))
        let cut = prompt.copy(strokingWithWidth: 62, lineCap: .round, lineJoin: .round, miterLimit: 1)
        let shape = blossom.normalized().subtracting(cut)
        var unit = CGAffineTransform(scaleX: 0.9 / 614, y: 0.9 / 614).translatedBy(x: -512, y: -512)
            .concatenating(CGAffineTransform(translationX: 0.5, y: 0.5))
        return shape.copy(using: &unit) ?? shape
    }()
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
        shape.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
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
        effectiveAppearance.performAsCurrentDrawingAppearance { shape.fillColor = color.cgColor }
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
