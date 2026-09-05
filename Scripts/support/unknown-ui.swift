// A window whose UI the robot has no rule for.
//
// The escalation acceptance test needs a goal that local reasoning genuinely cannot resolve. The
// controls here are deliberately named in the vocabulary of a made-up device rather than in the
// vocabulary of the intent parser: "Engage Cascade" is not "press Continue", nothing in the robot
// knows what a cascade is, and the semantic finder has nothing to match a goal like "get the
// reactor to steady state" against.
//
// What it does have is an ordinary accessibility tree — buttons with labels and a status field —
// so once something *proposes* an action, every step after that is the robot's usual machinery.
import AppKit

final class Controller: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var status: NSTextField!
    var stage = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        let frame = NSRect(x: 300, y: 260, width: 620, height: 320)
        window = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = "Cascade Console"

        status = NSTextField(labelWithString: "Reactor: dormant")
        status.font = .systemFont(ofSize: 22, weight: .semibold)
        status.textColor = .black
        status.setAccessibilityIdentifier("cascade.status")

        let engage = NSButton(title: "Engage Cascade", target: self, action: #selector(engage))
        engage.setAccessibilityIdentifier("cascade.engage")
        let purge = NSButton(title: "Purge Manifold", target: self, action: #selector(purge))
        purge.setAccessibilityIdentifier("cascade.purge")
        let stabilise = NSButton(title: "Stabilise Core", target: self, action: #selector(stabilise))
        stabilise.setAccessibilityIdentifier("cascade.stabilise")

        for button in [engage, purge, stabilise] {
            button.bezelStyle = .rounded
            button.font = .systemFont(ofSize: 16)
        }

        let buttons = NSStackView(views: [engage, purge, stabilise])
        buttons.orientation = .horizontal
        buttons.spacing = 16

        let stack = NSStackView(views: [status, buttons])
        stack.orientation = .vertical
        stack.spacing = 40
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.white.cgColor
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The only route to steady state: engage, then stabilise. Purging at any point resets it,
    /// so a robot that presses buttons at random does not stumble into success.
    @objc func engage() {
        stage = stage == 0 ? 1 : stage
        render()
    }

    @objc func stabilise() {
        if stage == 1 { stage = 2 }
        render()
    }

    @objc func purge() {
        stage = 0
        render()
    }

    private func render() {
        switch stage {
        case 1: status.stringValue = "Reactor: cascading"
        case 2: status.stringValue = "Reactor: steady state"
        default: status.stringValue = "Reactor: dormant"
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let controller = Controller()
app.delegate = controller
app.run()
