import AppKit
import SwiftUI

/// A borderless panel that floats above other windows on every Space (including full-screen
/// apps), never activates the app when clicked, and keeps its top edge fixed as it resizes.
final class FloatingPanel: NSPanel {
    init<Content: View>(content: Content) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 120, height: 34),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        // Above the menu bar, so the pill can sit on it (menus still open above it).
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // The panel moves itself (see `sendEvent`): a system window drag stops the window's
        // top at the menu bar, which keeps the glass a margin below the top of the screen.
        isMovableByWindowBackground = false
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

    /// AppKit keeps a window's top below the menu bar on screen changes; this one may sit on it.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    // MARK: - Drag

    /// A press anywhere on the panel (except the width handle, which turns `isMovable` off)
    /// drags it once the pointer moves a few points; a press that doesn't move stays a click.
    private struct Drag {
        let downInWindow: NSPoint
        let downOnScreen: NSPoint
        let startOrigin: NSPoint
        var moving = false
    }
    private var drag: Drag?
    static let dragThreshold: CGFloat = 3

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            super.sendEvent(event)
            // After the views saw it: the width handle sets `isMovable` off on its mouseDown.
            drag = isMovable ? Drag(downInWindow: event.locationInWindow,
                                    downOnScreen: convertPoint(toScreen: event.locationInWindow),
                                    startOrigin: frame.origin) : nil
        case .leftMouseDragged:
            guard var d = drag, isMovable else { return super.sendEvent(event) }
            let point = convertPoint(toScreen: event.locationInWindow)
            let delta = NSPoint(x: point.x - d.downOnScreen.x, y: point.y - d.downOnScreen.y)
            if !d.moving, hypot(delta.x, delta.y) < Self.dragThreshold { return super.sendEvent(event) }
            if !d.moving {
                // The press became a drag: the views see the pointer leave, so the press under
                // it (a row, the pill) is no longer a click in the making.
                super.sendEvent(away(event, from: d))
            }
            d.moving = true
            drag = d
            setFrameOrigin(clampedOrigin(NSPoint(x: d.startOrigin.x + delta.x, y: d.startOrigin.y + delta.y),
                                         pointer: point))
        case .leftMouseUp:
            guard let d = drag, d.moving else {
                drag = nil
                return super.sendEvent(event)
            }
            drag = nil
            // The window moved with the pointer, so in window terms it never moved and the
            // views would take the release for a click: they get it far from the press instead.
            super.sendEvent(away(event, from: d))
        default:
            super.sendEvent(event)
        }
    }

    /// `event` moved far outside the window, for the views.
    private func away(_ event: NSEvent, from d: Drag) -> NSEvent {
        NSEvent.mouseEvent(with: event.type, location: NSPoint(x: d.downInWindow.x + 10_000, y: d.downInWindow.y + 10_000),
                           modifierFlags: event.modifierFlags, timestamp: event.timestamp, windowNumber: windowNumber,
                           context: nil, eventNumber: event.eventNumber, clickCount: event.clickCount,
                           pressure: event.type == .leftMouseUp ? 0 : 1) ?? event
    }

    /// The glass may reach the very top of the screen under the pointer (the window's own top
    /// is `Theme.shadowMargin` above the glass) but no higher.
    private func clampedOrigin(_ origin: NSPoint, pointer: NSPoint) -> NSPoint {
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? self.screen ?? NSScreen.main
        guard let top = screen?.frame.maxY else { return origin }
        return NSPoint(x: origin.x, y: min(origin.y, top + Theme.shadowMargin - frame.height))
    }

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

    /// Where the glass's top-left corner is (not the window's, so the room kept around the
    /// glass for its shadow can change without moving the glass). Positions saved by older
    /// builds: the window's corner with 20 pt of room, and before that the glass's corner.
    private static let glassKey = "panelGlassTopLeft"
    private static let windowKey = "panelWindowTopLeft"
    private static let oldGlassKey = "panelTopLeftCorner"

    func savePosition() {
        let glass = NSPoint(x: frame.minX + Theme.shadowMargin, y: frame.maxY - Theme.shadowMargin)
        UserDefaults.standard.set(NSStringFromPoint(glass), forKey: Self.glassKey)
    }

    private func restorePosition() {
        let defaults = UserDefaults.standard
        var glass = defaults.string(forKey: Self.glassKey).map(NSPointFromString)
        if glass == nil, let window = defaults.string(forKey: Self.windowKey).map(NSPointFromString) {
            glass = NSPoint(x: window.x + 20, y: window.y - 20)
        }
        if glass == nil { glass = defaults.string(forKey: Self.oldGlassKey).map(NSPointFromString) }
        if let glass, NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(glass) }) {
            setFrameTopLeftPoint(NSPoint(x: glass.x - Theme.shadowMargin, y: glass.y + Theme.shadowMargin))
            return
        }
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        setFrameTopLeftPoint(NSPoint(x: visible.midX - 40 - Theme.shadowMargin, y: visible.maxY - 8 + Theme.shadowMargin))
    }
}
