// A window whose content accessibility genuinely cannot describe.
//
// The OCR acceptance test needs an application that renders text without publishing it — a
// canvas, a game, a remote desktop, a custom-drawn UI. Preview showing a PNG used to serve, but
// macOS now runs its own on-device image description and hands the text back through
// accessibility, which makes it a poor stand-in for an opaque application.
//
// A custom `NSView` that draws with Core Graphics publishes nothing: there is no `NSTextField`
// behind it, no attributed string, no accessibility child. That is exactly the situation OCR
// exists for, and it is reproducible on any Mac.
import AppKit

let arguments = CommandLine.arguments
let seconds = arguments.count > 1 ? (Double(arguments[1]) ?? 30) : 30
// `--labelled` additionally places real text fields, which *are* published through
// accessibility. That mode exists so the acceptance script can check that OCR and accessibility
// agree about where the same words are — a comparison that needs both channels to describe one
// window whose position is known and is not moving.
let labelled = arguments.contains("--labelled")
let phrases = {
    let rest = arguments.dropFirst().filter { $0 != "--labelled" && Double($0) == nil }
    return rest.isEmpty ? ["Launch Sequence", "Confirm Payload", "Abort Mission"] : Array(rest)
}()

final class DrawnTextView: NSView {
    let lines: [String]
    init(frame: NSRect, lines: [String]) {
        self.lines = lines
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }

    // Nothing is published. There is no text field behind this, no attributed string and no
    // accessibility child — only pixels drawn with Core Graphics.
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        for (index, line) in lines.enumerated() {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 38, weight: .semibold),
                .foregroundColor: NSColor.black,
                .paragraphStyle: style,
            ]
            let y = bounds.height - 120 - CGFloat(index) * 90
            line.draw(in: NSRect(x: 0, y: y, width: bounds.width, height: 60), withAttributes: attributes)
        }
    }
}

final class Controller: NSObject, NSApplicationDelegate {
    var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        let frame = NSRect(x: 260, y: 220, width: 760, height: 460)
        window = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = "Opaque Content"
        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        content.addSubview(DrawnTextView(
            frame: NSRect(origin: .zero, size: frame.size), lines: phrases
        ))
        if labelled {
            // Real controls, at known positions. Accessibility publishes these; the drawn text
            // above it does not. One window, two channels, directly comparable.
            for (index, word) in ["Alignment", "Reference", "Baseline"].enumerated() {
                let field = NSTextField(labelWithString: word)
                field.font = .systemFont(ofSize: 22, weight: .regular)
                // Explicit, not `labelColor`: in dark mode that resolves to white, and white text
                // on the white background this view draws is invisible to a camera and perfectly
                // visible to accessibility — which would make the two channels "disagree" for a
                // reason that has nothing to do with coordinates.
                field.textColor = .black
                field.drawsBackground = false
                field.frame = NSRect(x: 40, y: 40 + CGFloat(index) * 40, width: 260, height: 30)
                content.addSubview(field)
            }
        }
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let onScreen = window.frame
        let description: [String: Any] = [
            "x": onScreen.minX, "y": screenHeight - onScreen.maxY,
            "width": onScreen.width, "height": onScreen.height,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: description),
           let line = String(data: data, encoding: .utf8) {
            print(line)
            fflush(stdout)
        }

        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in NSApp.terminate(nil) }
    }
}

let application = NSApplication.shared
let controller = Controller()
application.delegate = controller
application.setActivationPolicy(.regular)
application.run()
