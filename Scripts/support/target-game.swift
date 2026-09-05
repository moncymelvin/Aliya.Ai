// A target-clicking game, for the visual control acceptance test.
//
// The design point: the *target* is only visible in pixels — it is drawn with Core Graphics and
// published nowhere — while the *score* is an ordinary accessibility label. So the robot must use
// vision to play, and the test can verify the result through a completely different channel.
// Checking a vision system with the same vision system proves nothing.
import AppKit

let arguments = CommandLine.arguments
let seconds = arguments.count > 1 ? (Double(arguments[1]) ?? 30) : 30
let targetSize: CGFloat = arguments.count > 2 ? CGFloat(Double(arguments[2]) ?? 90) : 90

final class GameView: NSView {
    var target = CGPoint(x: 100, y: 100)
    var size: CGFloat = 90
    /// Points per tick, and the reason the target moves at all when nobody is hitting it.
    ///
    /// A target that only moved when it was hit made the playfield perfectly static between
    /// hits — and a static screen is one ScreenCaptureKit stops sending frames for, because
    /// nothing has changed. The robot then had nothing to look at, which is correct behaviour
    /// on both sides and useless as a test. Real games move.
    var drift = CGPoint(x: 3, y: 2)
    var onHit: (() -> Void)?

    // Nothing about the playfield is published. This is a canvas.
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: target.x, y: target.y, width: size, height: size)).fill()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let rect = NSRect(x: target.x, y: target.y, width: size, height: size)
        if rect.contains(point) { onHit?() }
    }
}

final class Controller: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var view: GameView!
    var score = 0
    var label: NSTextField!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let frame = NSRect(x: 240, y: 200, width: 900, height: 620)
        window = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = "AIRobot Target Game"

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))

        view = GameView(frame: NSRect(x: 0, y: 40, width: frame.width, height: frame.height - 40))
        view.size = targetSize
        view.onHit = { [weak self] in self?.hit() }
        container.addSubview(view)

        // The score, as an ordinary label: this *is* published through accessibility, on purpose.
        // It is the independent channel the test verifies through.
        label = NSTextField(labelWithString: "Score: 0")
        label.frame = NSRect(x: 12, y: 8, width: 400, height: 24)
        label.font = .systemFont(ofSize: 16, weight: .medium)
        label.setAccessibilityIdentifier("score")
        container.addSubview(label)

        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let onScreen = window.frame
        let description: [String: Any] = [
            "x": onScreen.minX, "y": screenHeight - onScreen.maxY,
            "width": onScreen.width, "height": onScreen.height,
            "targetSize": targetSize,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: description),
           let line = String(data: data, encoding: .utf8) {
            print(line)
            fflush(stdout)
        }

        moveTarget()

        // The playfield is never still.
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.drift()
        }

        // Keeps itself in front for the duration. A test fixture that loses the focus to whatever
        // else the machine is doing turns a real result into a flake — and the thing under test
        // is the robot, not the window server's focus policy.
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, !NSApp.isActive else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }

        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in NSApp.terminate(nil) }
    }

    /// Move the target a little, bouncing off the edges.
    func drift() {
        var next = CGPoint(
            x: view.target.x + view.drift.x,
            y: view.target.y + view.drift.y
        )
        let maximumX = view.bounds.width - view.size - 20
        let maximumY = view.bounds.height - view.size - 20
        if next.x < 20 || next.x > maximumX {
            view.drift.x *= -1
            next.x = min(max(20, next.x), maximumX)
        }
        if next.y < 20 || next.y > maximumY {
            view.drift.y *= -1
            next.y = min(max(20, next.y), maximumY)
        }
        view.target = next
        view.needsDisplay = true
    }

    func hit() {
        score += 1
        label.stringValue = "Score: \(score)"
        moveTarget()
    }

    /// Somewhere new, far enough from where it was that a stale click cannot score again.
    func moveTarget() {
        let inset = view.size + 20
        var next = view.target
        while hypot(next.x - view.target.x, next.y - view.target.y) < view.size * 2 {
            next = CGPoint(
                x: .random(in: 20...(view.bounds.width - inset)),
                y: .random(in: 20...(view.bounds.height - inset))
            )
        }
        view.target = next
        view.needsDisplay = true
    }
}

let application = NSApplication.shared
let controller = Controller()
application.delegate = controller
application.setActivationPolicy(.regular)
application.run()
