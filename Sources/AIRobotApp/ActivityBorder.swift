import AppKit

/// A blinking yellow frame around the screen while Aliya is acting.
///
/// The point is consent made visible: a robot that moves the mouse and presses keys must never be
/// ambiguous about *when* it is doing so. While a task runs, every display wears this border —
/// pulsing so it cannot be mistaken for a stuck overlay — and the moment the task ends it is gone.
///
/// The window is click-through (`ignoresMouseEvents`), above everything but the screen saver, and
/// joins the Space it is summoned on. When Aliya's work lives on its own desktop, the border
/// appears there — the working desktop stays untouched, exactly as a person supervising from the
/// next room would want it.
@MainActor
final class ActivityBorder {

    private var windows: [NSWindow] = []
    private var timer: Timer?

    func show() {
        guard windows.isEmpty else { return }
        for screen in NSScreen.screens {
            let window = NSWindow(
                contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.level = .screenSaver
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.contentView = BorderView(frame: NSRect(origin: .zero, size: screen.frame.size))
            window.orderFrontRegardless()
            windows.append(window)
        }
        // The pulse. A timer rather than Core Animation because the window has no backing layer
        // hierarchy worth building for two alpha values.
        let pulsing = windows
        var dim = false
        timer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: true) { _ in
            dim.toggle()
            let alpha: CGFloat = dim ? 0.25 : 1.0
            Task { @MainActor in
                for window in pulsing { window.animator().alphaValue = alpha }
            }
        }
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
    }

    private final class BorderView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let inset: CGFloat = 3
            let path = NSBezierPath(
                roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: 12, yRadius: 12
            )
            path.lineWidth = 6
            NSColor.systemYellow.setStroke()
            path.stroke()
        }
    }
}

/// One border for the whole app: two tasks overlapping must not stack two frames.
@MainActor
enum ActivityBorderShared {
    static let instance = ActivityBorder()
}
