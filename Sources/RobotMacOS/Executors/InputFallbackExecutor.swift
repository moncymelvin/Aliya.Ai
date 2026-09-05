import Foundation
import RobotKit

/// Tier 8 executor: synthesized keyboard and mouse input.
///
/// The floor of the hierarchy, and the only executor that acts on coordinates. It exists because
/// some things genuinely have no structured path — a canvas, a game, a custom-drawn control, an
/// app with accessibility switched off — and because typing is sometimes the only way to get
/// text into a field that will not accept a programmatic value.
///
/// Everything it does is reported at reduced confidence by the engine, on the grounds that
/// "I clicked where I believe the button is" is a weaker claim than "I pressed that button".
public struct InputFallbackExecutor: ActionExecutor {
    public let identifier = "input-fallback"
    public let tier: ExecutionTier = .rawInput

    private let input: InputSynthesizer
    private let launcher: ApplicationLauncher
    private let permissions: PermissionManager

    public init(input: InputSynthesizer, launcher: ApplicationLauncher, permissions: PermissionManager = PermissionManager()) {
        self.input = input
        self.launcher = launcher
        self.permissions = permissions
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard permissions.hasMinimumPermissions else { return nil }

        switch intent {
        case .typeText(let text):
            // Direct typing has no target to resolve — it goes wherever focus is. That is
            // exactly why it is only ever reached when a caller asked for it explicitly.
            return ExecutorBid(
                confidence: 1.0,
                detail: "type \(text.count) characters into the focused element",
                resolvedTarget: await focusDescription(context)
            )

        case .pressKey(let stroke):
            guard KeyCodeMap.keyCode(for: stroke.key) != nil else {
                return ExecutorBid(confidence: 0.0, detail: "unknown key \(stroke.key)")
            }
            return ExecutorBid(
                confidence: 1.0,
                detail: "synthesize \(stroke.describedText)",
                resolvedTarget: await focusDescription(context)
            )

        case .pointerClick(let x, let y, let clicks):
            return ExecutorBid(confidence: 1.0,
                detail: "click at \(Int(x)),\(Int(y))\(clicks > 1 ? " x\(clicks)" : "")",
                resolvedTarget: "\(Int(x)),\(Int(y))")

        case .pointerDrag(let fx, let fy, let tx, let ty, _):
            return ExecutorBid(confidence: 1.0,
                detail: "drag \(Int(fx)),\(Int(fy)) to \(Int(tx)),\(Int(ty))",
                resolvedTarget: "\(Int(fx)),\(Int(fy)) → \(Int(tx)),\(Int(ty))")

        case .press(let query):
            // Only worth attempting when the element is known and has a real frame to aim at.
            let state = await context.snapshot()
            var actionable = query
            actionable.requireActionable = false
            guard let match = context.finder.findOne(actionable, in: state),
                  let frame = match.element.frame, !frame.isEmpty else { return nil }
            return ExecutorBid(
                confidence: match.score * 0.8,
                detail: "click at (\(Int(frame.center.x)), \(Int(frame.center.y))) — center of \(match.element.compactDescription)",
                resolvedTarget: match.element.compactDescription
            )

        case .setText(let query, let text):
            let state = await context.snapshot()
            guard let match = context.finder.findOne(query, in: state) else { return nil }
            return ExecutorBid(
                confidence: match.score * 0.8,
                detail: "focus \(match.element.compactDescription), select all, type \(text.count) characters",
                resolvedTarget: match.element.compactDescription
            )

        case .clearText(let query):
            let state = await context.snapshot()
            guard let match = context.finder.findOne(query, in: state) else { return nil }
            return ExecutorBid(
                confidence: match.score * 0.8,
                detail: "focus \(match.element.compactDescription), select all, delete",
                resolvedTarget: match.element.compactDescription
            )

        case .scroll(let query, let direction, let amount):
            let state = await context.snapshot()
            let point = query.flatMap { context.finder.findOne($0, in: state) }?.element.frame?.center
            return ExecutorBid(
                confidence: 0.8,
                detail: "scroll \(direction.rawValue) x\(amount)\(point.map { " at (\(Int($0.x)), \(Int($0.y)))" } ?? " at the pointer")"
            )

        default:
            return nil
        }
    }

    private func focusDescription(_ context: ActionContext) async -> String {
        let state = await context.snapshot()
        if let focused = state.focusedElement.flatMap({ state.element($0) }) {
            return focused.compactDescription
        }
        return state.frontmostApplicationNode.map { "focused element of \($0.name)" } ?? "the focused element"
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        try permissions.requireAccessibility()
        try await context.control.checkpoint()

        switch intent {
        case .typeText(let text):
            try await input.type(text)
            return ActionOutcome(detail: "typed \(text.count) characters", confidence: 0.9)

        case .pressKey(let stroke):
            try await input.press(stroke)
            return ActionOutcome(detail: "pressed \(stroke.describedText)", confidence: 0.95)

        case .pointerClick(let x, let y, let clicks):
            try await input.click(at: RobotPoint(x: x, y: y), clickCount: max(1, clicks))
            return ActionOutcome(detail: "clicked \(Int(x)),\(Int(y))", confidence: 0.9)

        case .pointerDrag(let fx, let fy, let tx, let ty, let seconds):
            try await input.drag(from: RobotPoint(x: fx, y: fy), to: RobotPoint(x: tx, y: ty),
                                 seconds: seconds)
            return ActionOutcome(detail: "dragged to \(Int(tx)),\(Int(ty))", confidence: 0.9)

        case .press(let query):
            let (node, frame) = try await targetFrame(query, context: context, requireActionable: false)
            try await focusOwningApplication(of: node, context: context)
            try await input.click(at: frame.center)
            return ActionOutcome(
                detail: "clicked (\(Int(frame.center.x)), \(Int(frame.center.y))) — center of \(node.compactDescription)",
                confidence: 0.75
            )

        case .setText(let query, let text):
            let (node, frame) = try await targetFrame(query, context: context, requireActionable: false)
            try await focusOwningApplication(of: node, context: context)
            try await input.click(at: frame.center)
            try await input.press(KeyStroke(key: "a", modifiers: [.command]))
            if text.isEmpty {
                try await input.press(KeyStroke(key: "delete"))
            } else {
                try await input.type(text)
            }
            return ActionOutcome(detail: "typed into \(node.compactDescription)", confidence: 0.7)

        case .clearText(let query):
            let (node, frame) = try await targetFrame(query, context: context, requireActionable: false)
            try await focusOwningApplication(of: node, context: context)
            try await input.click(at: frame.center)
            try await input.press(KeyStroke(key: "a", modifiers: [.command]))
            try await input.press(KeyStroke(key: "delete"))
            return ActionOutcome(detail: "cleared \(node.compactDescription)", confidence: 0.7)

        case .scroll(let query, let direction, let amount):
            let state = await context.snapshot()
            let point = query.flatMap { context.finder.findOne($0, in: state) }?.element.frame?.center
            try await input.scroll(direction: direction, amount: amount, at: point)
            return ActionOutcome(detail: "scrolled \(direction.rawValue) x\(amount)", confidence: 0.8)

        default:
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
    }

    private func targetFrame(
        _ query: ElementQuery,
        context: ActionContext,
        requireActionable: Bool
    ) async throws -> (UIElementNode, RobotRect) {
        var adjusted = query
        adjusted.requireActionable = requireActionable
        let state = await context.snapshot()
        guard let match = context.finder.findOne(adjusted, in: state) else {
            throw RobotError.elementNotFound(query: adjusted.describedText, searched: state.elements.count)
        }
        guard let frame = match.element.frame, !frame.isEmpty else {
            throw RobotError.elementNotActionable(
                element: match.element.compactDescription,
                requested: "click (element has no on-screen frame)"
            )
        }
        return (match.element, frame)
    }

    /// Bring the owning application forward before clicking or typing into it.
    ///
    /// Synthesized events go to whatever is frontmost, not to the element we resolved. Skipping
    /// this step is how a robot ends up typing a password into the wrong window.
    private func focusOwningApplication(of node: UIElementNode, context: ActionContext) async throws {
        let state = await context.snapshot()
        guard state.frontmostApplication != node.applicationID else { return }
        guard let app = state.application(node.applicationID) else { return }

        let selector: ApplicationSelector = app.bundleIdentifier.map { .bundleIdentifier($0) }
            ?? .processIdentifier(app.processIdentifier)
        _ = try await launcher.focus(selector)
        // Activation is asynchronous inside the window server; events posted immediately after
        // can still land in the previous frontmost app.
        try await Task.sleep(for: .milliseconds(150))
    }
}
