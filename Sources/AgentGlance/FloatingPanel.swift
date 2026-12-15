import AppKit
import SwiftUI

/// A borderless panel that floats above other windows on every Space (including full-screen
/// apps), never activates the app when clicked, and keeps its top edge fixed as it resizes.
final class FloatingPanel: NSPanel {
    init<Content: View>(content: Content) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 120, height: 34),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)  // dark glass and white text in both modes
        let host = NSHostingController(rootView: content)
        host.sizingOptions = []  // sized by fit(_:) so collapse animations aren't clipped
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = .clear
        contentViewController = host
        restorePosition()
    }

    override var canBecomeKey: Bool { false }  // never takes keyboard focus from your app
    override var canBecomeMain: Bool { false }

    // MARK: - Size

    private var pendingShrink: DispatchWorkItem?
    /// How long a collapse animation runs before the window shrinks to fit.
    static let shrinkDelay: TimeInterval = 0.32

    /// Spare height the window keeps below the list. A preview or a dictation line opening
    /// under a row grows the list into it, so the window itself doesn't resize: a resize can
    /// reach the screen a frame apart from the list's own layout, which shows as a jump.
    static let headroom: CGFloat = 260

    /// The window is always bigger than the expanded list (the area around the glass is fully
    /// transparent, so clicks there fall through to the windows below). It resizes when the
    /// width changes or the spare height runs out or piles up: at once when growing, after the
    /// collapse animation when shrinking. The top-left corner stays put, so the pill never
    /// moves and the list grows to the right and down.
    func fit(_ size: CGSize) {
        let spare = frame.height - ceil(size.height)
        let heightFits = spare >= 0 && spare <= 2 * Self.headroom
        let target = NSSize(width: ceil(size.width),
                            height: heightFits ? frame.height : ceil(size.height) + Self.headroom)
        pendingShrink?.cancel()
        guard target != frame.size else { return }
        if target.width >= frame.width && target.height >= frame.height {
            resize(to: target)
        } else {
            let work = DispatchWorkItem { [weak self] in self?.resize(to: target) }
            pendingShrink = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.shrinkDelay, execute: work)
        }
    }

    private func resize(to size: NSSize) {
        setFrame(NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height), display: true)
    }

    // MARK: - Position

    /// Where the window's top-left corner is. The window now has `Theme.shadowMargin` of room
    /// around the glass; a corner saved before that (old key) is moved out by that much so the
    /// glass itself stays where it was.
    private static let originKey = "panelWindowTopLeft"
    private static let oldOriginKey = "panelTopLeftCorner"

    func savePosition() {
        UserDefaults.standard.set(NSStringFromPoint(NSPoint(x: frame.minX, y: frame.maxY)), forKey: Self.originKey)
    }

    private func restorePosition() {
        var saved = UserDefaults.standard.string(forKey: Self.originKey)
        if saved == nil, let old = UserDefaults.standard.string(forKey: Self.oldOriginKey) {
            let p = NSPointFromString(old)
            saved = NSStringFromPoint(NSPoint(x: p.x - Theme.shadowMargin, y: p.y + Theme.shadowMargin))
        }
        if let saved {
            let topLeft = NSPointFromString(saved)
            if NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -20, dy: -20).contains(topLeft) }) {
                setFrameTopLeftPoint(topLeft)
                return
            }
        }
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        setFrameTopLeftPoint(NSPoint(x: visible.midX - 40 - Theme.shadowMargin, y: visible.maxY - 8 + Theme.shadowMargin))
    }
}
