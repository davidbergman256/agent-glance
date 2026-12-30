import AgentGlanceCore
import AppKit
import SwiftUI

/// The panel's surface: one slab of Apple's Liquid Glass that resizes between the pill and
/// the list. Its corners tighten into a capsule when it is as short as the pill.
struct GlassSlab: View {
    let cornerRadius: CGFloat

    var body: some View {
        ZStack {
            GlassShadow(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            GlassBody(cornerRadius: cornerRadius)
        }
        .allowsHitTesting(false)
    }
}

private struct GlassBody: NSViewRepresentable {
    let cornerRadius: CGFloat
    func makeNSView(context: Context) -> GlassBodyView { GlassBodyView(radius: cornerRadius) }
    func updateNSView(_ view: GlassBodyView, context: Context) { view.radius = cornerRadius }
}

/// Three layers, bottom to top:
/// 1. A light blur of what is behind the window. The glass above has none of its own, and
///    without one, text in the window underneath shows through sharp enough to fight ours.
/// 2. Liquid Glass in its "bubbles" preset (see `GlassVariant`): the standard glass turns
///    flat and frosted in a window that isn't active, and this panel never is.
/// 3. A translucent face matching the panel appearance, inset to leave a glass rim.
///
/// Layers 1 and 2's preset are private API, used only where `PrivateAPIPolicy` allows (macOS 26,
/// `plainGlass` off). Elsewhere the panel is the public glass under the same face.
final class GlassBodyView: NSView {
    var radius: CGFloat { didSet { needsLayout = true } }
    private let blur = BackdropBlurView(radius: Theme.glassBlur)
    private let glass = NSGlassEffectView()
    private let face = NSView()

    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
        GlassVariantBridge.apply(.bubbles, to: glass)
        face.wantsLayer = true
        face.layer?.cornerCurve = .continuous
        for view in [blur, glass, face].compactMap({ $0 }) { addSubview(view) }
        updateFace()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFace()
    }

    private func updateFace() {
        face.layer?.backgroundColor = Theme.glassFace(for: effectiveAppearance).cgColor
    }

    override func layout() {
        super.layout()
        let r = min(radius, bounds.width / 2, bounds.height / 2)
        blur?.frame = bounds
        blur?.layer?.cornerRadius = r
        glass.frame = bounds
        glass.cornerRadius = r
        face.frame = bounds.insetBy(dx: Self.rim, dy: Self.rim)
        face.layer?.cornerRadius = max(0, r - Self.rim)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// How much of the glass's edge the face leaves uncovered.
    private static let rim: CGFloat = 1.5
}

/// The window server's backdrop layer with a blur on it: it samples what is on screen behind
/// the window and blurs it on the GPU, at no cost to the app. `CABackdropLayer` is what the
/// system's own blurs are built on but is not public API; if a future macOS drops it, or
/// `PrivateAPIPolicy` rules it out, this is nil and the glass goes without.
final class BackdropBlurView: NSView {
    init?(radius: Double) {
        guard PrivateAPIPolicy.allowedHere else { return nil }
        guard let layerClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              let blur = filterClass.perform(NSSelectorFromString("filterWithType:"), with: "gaussianBlur")?
                  .takeUnretainedValue() as? NSObject
        else { return nil }
        let backdrop = layerClass.init()
        // Setting a key the class doesn't have would raise; check them first.
        guard ["setWindowServerAware:", "setScale:"].allSatisfy({ backdrop.responds(to: NSSelectorFromString($0)) })
        else { return nil }
        blur.setValue(radius, forKey: "inputRadius")
        blur.setValue(true, forKey: "inputNormalizeEdges")
        backdrop.setValue(true, forKey: "windowServerAware")
        backdrop.setValue(0.5, forKey: "scale")
        backdrop.filters = [blur]
        backdrop.cornerCurve = .continuous
        backdrop.masksToBounds = true
        super.init(frame: .zero)
        layer = backdrop
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A soft shadow under the shape, cut out beneath it so it never darkens the glass itself.
private struct GlassShadow<S: Shape>: View {
    let shape: S

    var body: some View {
        shape
            .fill(.black)
            .shadow(color: .black.opacity(0.3), radius: 14, y: 7)
            .mask {
                Rectangle()
                    .padding(-Theme.shadowMargin)
                    .overlay { shape.fill(.black).blendMode(.destinationOut) }
                    .compositingGroup()
            }
    }
}
