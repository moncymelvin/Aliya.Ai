import ApplicationServices
import CoreGraphics
import Foundation
import RobotKit

/// Synthesized keyboard and mouse input.
///
/// The bottom of the execution hierarchy, and treated as such: nothing here knows what it is
/// clicking, only where. Every other tier exists so that this one is rarely reached, and when it
/// is, the result is reported with reduced confidence.
///
/// Two things are true of every method here: they require Accessibility permission, and they act
/// on whatever happens to be focused at that instant. That second property is why the executors
/// above always focus a target first and re-verify afterwards.
public struct InputSynthesizer: Sendable {
    private let logger: RobotLogger

    /// Pause between synthesized key events.
    ///
    /// Zero delay is unreliable in practice: many apps — Electron ones especially — coalesce or
    /// drop events that arrive in the same run loop pass. A few milliseconds costs nothing at
    /// human scale and removes a whole class of flaky failures.
    private let keystrokeDelay: Duration

    public init(logger: RobotLogger = .disabled, keystrokeDelayMilliseconds: Int = 8) {
        self.logger = logger
        self.keystrokeDelay = .milliseconds(keystrokeDelayMilliseconds)
    }

    private func makeSource() throws -> CGEventSource {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw RobotError.internalError("could not create CGEventSource — is Accessibility permission granted?")
        }
        return source
    }

    // MARK: - Text

    /// Type a string into whatever currently has focus.
    ///
    /// Uses `keyboardSetUnicodeString` rather than a keycode lookup, so it handles any character
    /// in any keyboard layout — accented characters, emoji, CJK — without a translation table.
    public func type(_ text: String) async throws {
        guard !text.isEmpty else { return }
        let source = try makeSource()

        // Chunked rather than one event per character: a 500-character paste as 500 event pairs
        // takes seconds. Chunks keep it fast while staying under the size at which apps start
        // dropping the tail of a Unicode payload.
        for chunk in text.chunked(intoUTF16Units: 16) {
            let utf16 = Array(chunk.utf16)

            guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                throw RobotError.internalError("could not create keyboard event")
            }

            keyDown.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            keyUp.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)

            keyDown.post(tap: .cghidEventTap)
            try await Task.sleep(for: keystrokeDelay)
            keyUp.post(tap: .cghidEventTap)
            try await Task.sleep(for: keystrokeDelay)
        }

        logger.debug("input", "typed text", ["length": "\(text.count)"])
    }

    // MARK: - Keys

    public func press(_ stroke: KeyStroke) async throws {
        guard let keyCode = KeyCodeMap.keyCode(for: stroke.key) else {
            throw RobotError.invalidArgument("unknown key \"\(stroke.key)\"")
        }
        let source = try makeSource()
        let flags = Self.eventFlags(for: stroke.modifiers)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw RobotError.internalError("could not create keyboard event for \(stroke.describedText)")
        }

        keyDown.flags = flags
        keyUp.flags = flags

        keyDown.post(tap: .cghidEventTap)
        try await Task.sleep(for: keystrokeDelay)
        keyUp.post(tap: .cghidEventTap)
        try await Task.sleep(for: keystrokeDelay)

        logger.debug("input", "pressed key", ["stroke": stroke.describedText])
    }

    /// Press and hold a key, without releasing it.
    ///
    /// Games and canvas applications distinguish "the key is down" from "the key was pressed" —
    /// holding right to keep moving is not the same as tapping it once — and a controller that
    /// can only tap cannot express the difference. The caller is responsible for releasing it,
    /// and `VisualControlSession` releases everything when a session ends, because a key left
    /// down after the robot stops keeps affecting the application.
    public func holdKey(_ stroke: KeyStroke) async throws {
        guard let keyCode = KeyCodeMap.keyCode(for: stroke.key) else {
            throw RobotError.invalidArgument("unknown key \"\(stroke.key)\"")
        }
        let source = try makeSource()
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) else {
            throw RobotError.internalError("could not create key-down event for \(stroke.describedText)")
        }
        event.flags = Self.eventFlags(for: stroke.modifiers)
        event.post(tap: .cghidEventTap)
        logger.debug("input", "held key", ["stroke": stroke.describedText])
    }

    public func releaseKey(_ stroke: KeyStroke) async throws {
        guard let keyCode = KeyCodeMap.keyCode(for: stroke.key) else {
            throw RobotError.invalidArgument("unknown key \"\(stroke.key)\"")
        }
        let source = try makeSource()
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw RobotError.internalError("could not create key-up event for \(stroke.describedText)")
        }
        event.flags = Self.eventFlags(for: stroke.modifiers)
        event.post(tap: .cghidEventTap)
        logger.debug("input", "released key", ["stroke": stroke.describedText])
    }

    private static func eventFlags(for modifiers: Set<KeyModifier>) -> CGEventFlags {
        var flags: CGEventFlags = []
        for modifier in modifiers {
            switch modifier {
            case .command: flags.insert(.maskCommand)
            case .shift: flags.insert(.maskShift)
            case .option: flags.insert(.maskAlternate)
            case .control: flags.insert(.maskControl)
            case .function: flags.insert(.maskSecondaryFn)
            }
        }
        return flags
    }

    // MARK: - Mouse

    /// Where the pointer is now, in global screen coordinates.
    ///
    /// A diagnostic, and the only way to confirm from outside that a click aimed at recognised
    /// text actually landed there — which is exactly what the OCR acceptance script checks.
    public nonisolated func mouseLocation() -> RobotPoint {
        guard let event = CGEvent(source: nil) else { return RobotPoint(x: 0, y: 0) }
        return RobotPoint(x: event.location.x, y: event.location.y)
    }

    public func moveMouse(to point: RobotPoint) throws {
        let source = try makeSource()
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: CGPoint(x: point.x, y: point.y),
            mouseButton: .left
        ) else {
            throw RobotError.internalError("could not create mouse move event")
        }
        event.post(tap: .cghidEventTap)
    }

    /// Click at a global screen coordinate.
    ///
    /// The cursor is moved first and given a moment to settle, because many controls only enter
    /// their pressed state after a mouse-moved event has told them the pointer is inside.
    public func click(at point: RobotPoint, button: MouseButton = .left, clickCount: Int = 1) async throws {
        let source = try makeSource()
        let position = CGPoint(x: point.x, y: point.y)

        try moveMouse(to: point)
        try await Task.sleep(for: .milliseconds(12))

        let (downType, upType, cgButton) = button.eventTypes

        for click in 1...max(1, clickCount) {
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType,
                                     mouseCursorPosition: position, mouseButton: cgButton),
                  let up = CGEvent(mouseEventSource: source, mouseType: upType,
                                   mouseCursorPosition: position, mouseButton: cgButton) else {
                throw RobotError.internalError("could not create mouse click event")
            }
            // Double- and triple-clicks are one field on the event, not two separate clicks;
            // posting two single clicks would open nothing.
            down.setIntegerValueField(.mouseEventClickState, value: Int64(click))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(click))

            down.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(10))
            up.post(tap: .cghidEventTap)
            if click < clickCount { try await Task.sleep(for: .milliseconds(40)) }
        }

        logger.debug("input", "clicked", [
            "x": "\(Int(point.x))", "y": "\(Int(point.y))",
            "button": "\(button)", "clicks": "\(clickCount)",
        ])
    }

    /// Press at one point, move to another over `seconds`, release — a real drag. Stepped so the
    /// system (and physics-driven UI like a game) sees the motion, not a teleport from end to end.
    public func drag(from start: RobotPoint, to end: RobotPoint, seconds: Double = 0.4,
                     button: MouseButton = .left) async throws {
        let source = try makeSource()
        let (downType, upType, cgButton) = button.eventTypes
        try moveMouse(to: start)
        try await Task.sleep(for: .milliseconds(20))
        CGEvent(mouseEventSource: source, mouseType: downType,
                mouseCursorPosition: CGPoint(x: start.x, y: start.y), mouseButton: cgButton)?
            .post(tap: .cghidEventTap)

        let steps = max(6, Int(seconds / 0.016))
        let dragType: CGEventType = button == .left ? .leftMouseDragged
            : (button == .right ? .rightMouseDragged : .otherMouseDragged)
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let x = start.x + (end.x - start.x) * t
            let y = start.y + (end.y - start.y) * t
            CGEvent(mouseEventSource: source, mouseType: dragType,
                    mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: cgButton)?
                .post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(UInt64(max(1, seconds * 1000 / Double(steps)))))
        }
        CGEvent(mouseEventSource: source, mouseType: upType,
                mouseCursorPosition: CGPoint(x: end.x, y: end.y), mouseButton: cgButton)?
            .post(tap: .cghidEventTap)
        logger.debug("input", "dragged", ["from": "\(Int(start.x)),\(Int(start.y))",
                                          "to": "\(Int(end.x)),\(Int(end.y))"])
    }

    public func scroll(direction: ScrollDirection, amount: Int, at point: RobotPoint? = nil) async throws {
        let source = try makeSource()
        if let point { try moveMouse(to: point) }

        let lines = Int32(max(1, amount))
        let (vertical, horizontal): (Int32, Int32)
        switch direction {
        case .up: (vertical, horizontal) = (lines, 0)
        case .down: (vertical, horizontal) = (-lines, 0)
        case .left: (vertical, horizontal) = (0, lines)
        case .right: (vertical, horizontal) = (0, -lines)
        }

        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .line,
            wheelCount: 2,
            wheel1: vertical,
            wheel2: horizontal,
            wheel3: 0
        ) else {
            throw RobotError.internalError("could not create scroll event")
        }
        event.post(tap: .cghidEventTap)
        try await Task.sleep(for: .milliseconds(20))

        logger.debug("input", "scrolled", ["direction": direction.rawValue, "amount": "\(amount)"])
    }

    public enum MouseButton: String, Sendable {
        case left, right, center

        var eventTypes: (CGEventType, CGEventType, CGMouseButton) {
            switch self {
            case .left: return (.leftMouseDown, .leftMouseUp, .left)
            case .right: return (.rightMouseDown, .rightMouseUp, .right)
            case .center: return (.otherMouseDown, .otherMouseUp, .center)
            }
        }
    }
}

private extension String {
    /// Split into pieces of at most `limit` UTF-16 units, never breaking a grapheme cluster —
    /// splitting a surrogate pair or a combining sequence would send garbage.
    func chunked(intoUTF16Units limit: Int) -> [String] {
        guard utf16.count > limit else { return [self] }
        var chunks: [String] = []
        var current = ""
        for character in self {
            if current.utf16.count + character.utf16.count > limit, !current.isEmpty {
                chunks.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
