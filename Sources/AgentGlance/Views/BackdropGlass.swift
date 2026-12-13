import AppKit
import SwiftUI

/// Our own glass, for a window that never takes focus. Liquid Glass (and every system
/// material) turns frosted and flat whenever its window isn't the active one, and this panel
/// never is. So the panel drives the compositor's backdrop layer itself: the window server
/// samples what's on screen behind the window, blurs and saturates it on the GPU, and keeps
/// that look whichever app is in front. The app does no work per frame.
///
/// `CABackdropLayer` is what system blurs are built on but isn't public API; if a future macOS
/// drops it, the panel falls back to the always-active system blur.
struct BackdropGlass: NSViewRepresentable {
    /// `.infinity` for a capsule.
    var cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSView {
        if let view = LensView(blur: Theme.glassBlur, saturation: Theme.glassSaturation) {
            view.radius = cornerRadius
            return view
        }
        let view = BackdropView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.radius = cornerRadius
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? Rounded)?.radius = cornerRadius
    }
}

@MainActor protocol Rounded: AnyObject { var radius: CGFloat { get set } }

extension NSView {
    fileprivate func applyRadius(_ radius: CGFloat) {
        layer?.cornerRadius = min(radius, bounds.height / 2, bounds.width / 2)
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }
}

final class BackdropView: NSVisualEffectView, Rounded {
    var radius: CGFloat = 0 { didSet { needsLayout = true } }
    override func layout() { super.layout(); wantsLayer = true; applyRadius(radius) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The compositor's own backdrop layer, configured directly: it samples what is on screen
/// behind the window, blurs and saturates it on the GPU, and never switches to an inactive look.
final class LensView: NSView, Rounded {
    var radius: CGFloat = 0 { didSet { needsLayout = true } }

    init?(blur: Double, saturation: Double) {
        guard let layerClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type
        else { return nil }
        func filter(_ type: String) -> NSObject? {
            filterClass.perform(NSSelectorFromString("filterWithType:"), with: type)?.takeUnretainedValue() as? NSObject
        }
        guard let blurFilter = filter("gaussianBlur"), let saturate = filter("colorSaturate") else { return nil }
        blurFilter.setValue(blur, forKey: "inputRadius")
        blurFilter.setValue(true, forKey: "inputNormalizeEdges")
        saturate.setValue(saturation, forKey: "inputAmount")
        let backdrop = layerClass.init()
        // Setting a key the class doesn't have would raise; check them all first.
        let setters = ["setWindowServerAware:", "setGroupName:", "setScale:"]
        guard setters.allSatisfy({ backdrop.responds(to: NSSelectorFromString($0)) }) else { return nil }
        backdrop.setValue(true, forKey: "windowServerAware")
        backdrop.setValue(UUID().uuidString, forKey: "groupName")
        backdrop.setValue(0.5, forKey: "scale")
        backdrop.filters = [blurFilter, saturate]
        super.init(frame: .zero)
        layer = backdrop
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }
    override func layout() { super.layout(); applyRadius(radius) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension View {
    /// The panel's surface: always-active blur behind, a sheen that lights the top like a
    /// glass lens, then the shadow and lit rim of `glassDepth`.
    func glassSurface<S: InsettableShape>(_ shape: S, cornerRadius: CGFloat) -> some View {
        background {
            ZStack {
                BackdropGlass(cornerRadius: cornerRadius)
                shape.fill(Color.black.opacity(Theme.glassDarken))
                shape.fill(LinearGradient(
                    stops: [.init(color: .white.opacity(0.10), location: 0),
                            .init(color: .white.opacity(0.02), location: 0.45),
                            .init(color: .clear, location: 1)],
                    startPoint: .top, endPoint: .bottom))
            }
            .allowsHitTesting(false)
        }
        .glassDepth(shape)
    }
}
