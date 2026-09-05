// A window with a square that moves along a known path, for the realtime acceptance test.
//
// Ground truth matters here. Measuring a pipeline against "whatever happens to be on screen"
// tells you it produced numbers; measuring it against a square whose position at every instant is
// known tells you whether the numbers are right. Detection, tracking, velocity and the
// buffer-to-screen coordinate conversion are all checkable against this.
//
// Prints its window frame and the motion parameters as JSON on the first line, then animates.
import AppKit

let arguments = CommandLine.arguments
let seconds = arguments.count > 1 ? (Double(arguments[1]) ?? 6) : 6
let pointsPerSecond = arguments.count > 2 ? (Double(arguments[2]) ?? 300) : 300

final class MovingSquareView: NSView {
    var squareOrigin = CGPoint(x: 0, y: 0)
    let squareSize: CGFloat = 80

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        NSColor.white.setFill()
        NSRect(x: squareOrigin.x, y: squareOrigin.y, width: squareSize, height: squareSize).fill()
    }
}

final class Controller: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var view: MovingSquareView!
    var startedAt = Date()
    var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let frame = NSRect(x: 200, y: 200, width: 900, height: 500)
        window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "AIRobot Motion Target"
        view = MovingSquareView(frame: NSRect(origin: .zero, size: frame.size))
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // The window's frame in *screen* coordinates, top-left origin — the space the robot works
        // in — so the test can convert expected positions without guessing.
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let onScreen = window.frame
        let description: [String: Any] = [
            "x": onScreen.minX,
            "y": screenHeight - onScreen.maxY,
            "width": onScreen.width,
            "height": onScreen.height,
            "contentHeight": view.frame.height,
            "squareSize": view.squareSize,
            "pointsPerSecond": pointsPerSecond,
            "seconds": seconds,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: description),
           let line = String(data: data, encoding: .utf8) {
            print(line)
            fflush(stdout)
        }

        startedAt = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed >= seconds { NSApp.terminate(nil); return }

            // A sweep left to right, wrapping. Predictable, and fast enough that a frame-rate
            // difference in the measured velocity is obvious.
            let travel = view.frame.width - view.squareSize
            let distance = elapsed * pointsPerSecond
            let x = travel > 0 ? distance.truncatingRemainder(dividingBy: travel) : 0
            view.squareOrigin = CGPoint(x: x, y: (view.frame.height - view.squareSize) / 2)
            view.needsDisplay = true
        }
    }
}

let application = NSApplication.shared
let controller = Controller()
application.delegate = controller
application.setActivationPolicy(.regular)
application.run()
