import ApplicationServices
import Foundation
import RobotKit

/// Tier 5 executor: perform the actions an element itself advertises.
///
/// This is the general-purpose path for any macOS application, and it is genuinely semantic —
/// `AXPress` on a button is the same message the app receives from a real click, delivered to
/// the specific control rather than to a coordinate. It is below the adapter and CLI tiers
/// because it still depends on the app exposing a sane accessibility tree, and above raw input
/// because it targets an element rather than a pixel.
public struct AccessibilityActionExecutor: ActionExecutor {
    public let identifier = "accessibility-action"
    public let tier: ExecutionTier = .accessibilityAction

    private let provider: AccessibilityPerceptionProvider
    private let permissions: PermissionManager

    public init(provider: AccessibilityPerceptionProvider, permissions: PermissionManager = PermissionManager()) {
        self.provider = provider
        self.permissions = permissions
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard permissions.hasMinimumPermissions else { return nil }

        switch intent {
        case .press(let query), .select(let query), .focusElement(let query), .clearText(let query):
            return await bidForElement(query, intent: intent, context: context, verb: verb(for: intent))
        case .setText(let query, let text):
            return await bidForElement(
                query,
                intent: intent,
                context: context,
                verb: "set value to \"\(text.count > 30 ? String(text.prefix(27)) + "..." : text)\""
            )
        case .scroll(let query, _, _):
            guard let query else { return nil }
            return await bidForElement(query, intent: intent, context: context, verb: "scroll to visible")
        default:
            return nil
        }
    }

    private func verb(for intent: RobotIntent) -> String {
        switch intent {
        case .press: return "AXPress"
        case .select: return "select"
        case .focusElement: return "set AXFocused"
        case .clearText: return "clear value"
        default: return "act on"
        }
    }

    private func bidForElement(
        _ query: ElementQuery,
        intent: RobotIntent,
        context: ActionContext,
        verb: String
    ) async -> ExecutorBid? {
        let state = await context.snapshot()
        guard let match = context.finder.findOne(effectiveQuery(query, for: intent), in: state) else {
            // The element is not in the current snapshot, but the snapshot may simply be stale —
            // the window could have opened since the last observation. Bid low; `execute` will
            // re-observe before giving up.
            return ExecutorBid(
                confidence: 0.35,
                detail: "\(verb) on \(query.describedText) (not in current state; will re-observe)"
            )
        }

        return ExecutorBid(
            confidence: match.score,
            detail: "\(verb) on \(match.element.compactDescription)",
            resolvedTarget: describeTarget(match, in: state)
        )
    }

    /// Narrow the query based on what is about to be done to the element.
    ///
    /// Pressing something requires it to be pressable; typing into it requires it to be a text
    /// input. Encoding that here rather than asking callers to remember it is what stops
    /// `press("Continue")` from ever resolving to a static label that happens to read "Continue".
    private func effectiveQuery(_ query: ElementQuery, for intent: RobotIntent) -> ElementQuery {
        var adjusted = query
        switch intent {
        case .press:
            adjusted.requireActionable = true
            if adjusted.roleHints.isEmpty {
                adjusted.roleHints = [.button, .menuItem, .menuBarItem, .checkBox, .radioButton, .link, .tab, .popUpButton]
            }
        case .setText, .clearText:
            if adjusted.role == nil, adjusted.roleHints.isEmpty {
                adjusted.roleHints = [.textField, .secureTextField, .textArea, .comboBox]
            }
        default:
            break
        }
        return adjusted
    }

    private func describeTarget(_ match: ElementMatch, in state: ComputerState) -> String {
        let window = match.element.windowID.flatMap { state.window($0) }?.title
        let app = state.application(match.element.applicationID)?.name
        var parts = [match.element.compactDescription]
        if let window { parts.append("in window \"\(window)\"") }
        if let app { parts.append("of \(app)") }
        return parts.joined(separator: " ")
    }

    // MARK: - Execution

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        try permissions.requireAccessibility()
        try await context.control.checkpoint()

        switch intent {
        case .press(let query):
            let (node, element) = try await resolve(query, intent: intent, context: context)
            return try await performPress(node: node, element: element, context: context)

        case .setText(let query, let text):
            let (node, element) = try await resolve(query, intent: intent, context: context)
            return try setText(text, node: node, element: element, context: context)

        case .clearText(let query):
            let (node, element) = try await resolve(query, intent: intent, context: context)
            return try setText("", node: node, element: element, context: context)

        case .focusElement(let query):
            let (node, element) = try await resolve(query, intent: intent, context: context)
            guard AXBridge.isSettable(element, kAXFocusedAttribute as CFString) else {
                throw RobotError.elementNotActionable(element: node.compactDescription, requested: "focus")
            }
            try AXBridge.setValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            return ActionOutcome(detail: "focused \(node.compactDescription)")

        case .select(let query):
            let (node, element) = try await resolve(query, intent: intent, context: context)
            if node.canPerform(.pick) {
                try AXBridge.perform(element, action: kAXPickAction)
                return ActionOutcome(detail: "AXPick on \(node.compactDescription)")
            }
            if AXBridge.isSettable(element, kAXSelectedAttribute as CFString) {
                try AXBridge.setValue(element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                return ActionOutcome(detail: "set AXSelected on \(node.compactDescription)")
            }
            if node.canPerform(.press) {
                try AXBridge.perform(element, action: kAXPressAction)
                return ActionOutcome(detail: "AXPress (as select) on \(node.compactDescription)")
            }
            throw RobotError.elementNotActionable(element: node.compactDescription, requested: "select")

        case .scroll(let query, _, _):
            guard let query else { throw RobotError.noExecutorAvailable(intent: intent.describedText) }
            let (node, element) = try await resolve(query, intent: intent, context: context)
            guard node.canPerform(.scrollToVisible) else {
                // Falls through to the raw-input scroll executor, which is the honest answer:
                // the accessibility API has no general "scroll this container by N lines".
                throw RobotError.elementNotActionable(element: node.compactDescription, requested: "scroll")
            }
            try AXBridge.perform(element, action: "AXScrollToVisible")
            return ActionOutcome(detail: "AXScrollToVisible on \(node.compactDescription)")

        default:
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
    }

    private func performPress(
        node: UIElementNode,
        element: AXElement,
        context: ActionContext
    ) async throws -> ActionOutcome {
        // Prefer the element's own press action; fall back to the semantically equivalent ones
        // some controls expose instead (`AXConfirm` on a default button, `AXPick` on a menu).
        let preferred: [(ElementAction.Kind, String)] = [
            (.press, kAXPressAction),
            (.confirm, kAXConfirmAction),
            (.pick, kAXPickAction),
        ]

        for (kind, action) in preferred where node.canPerform(kind) {
            try AXBridge.perform(element, action: action)
            return ActionOutcome(
                detail: "\(action) on \(node.compactDescription)",
                confidence: 1.0
            )
        }

        // Perception does not spend a round trip listing actions on roles that essentially never
        // have one. If we are being asked to press such an element anyway, ask it directly —
        // one call, on one element, rather than one per element on every observation.
        let live = node.actions.isEmpty
            ? AXBridge.actionNames(element).map {
                ElementAction(name: $0, kind: AXRoleMapping.actionKind(for: $0))
            }
            : node.actions
        for (kind, action) in preferred where live.contains(where: { $0.kind == kind }) {
            try AXBridge.perform(element, action: action)
            return ActionOutcome(
                detail: "\(action) on \(node.compactDescription)",
                confidence: 1.0
            )
        }

        throw RobotError.elementNotActionable(
            element: node.compactDescription,
            requested: "press (available: \(live.map(\.name).joined(separator: ", ")))"
        )
    }

    private func setText(
        _ text: String,
        node: UIElementNode,
        element: AXElement,
        context: ActionContext
    ) throws -> ActionOutcome {
        guard AXBridge.isSettable(element, kAXValueAttribute as CFString) else {
            // Not a failure of the plan, just of this tier: the keyboard executor can focus the
            // field and type into it. Signalling `elementNotActionable` is what triggers that.
            throw RobotError.elementNotActionable(
                element: node.compactDescription,
                requested: "set value (AXValue is read-only)"
            )
        }

        // Focus first where possible. Some fields only commit a programmatic value change once
        // they have been the first responder, and the difference is invisible until a form
        // silently submits empty.
        if AXBridge.isSettable(element, kAXFocusedAttribute as CFString) {
            try? AXBridge.setValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }

        try AXBridge.setValue(element, kAXValueAttribute as CFString, text as CFString)

        let readBack = AXBridge.string(element, kAXValueAttribute as CFString)
        guard readBack == text else {
            throw RobotError.actionFailed(
                element: node.compactDescription,
                action: "setValue",
                reason: "value read back as \"\(readBack ?? "nil")\" instead of the requested text"
            )
        }

        return ActionOutcome(
            detail: "set AXValue on \(node.compactDescription)",
            observedChanges: [.elementValueChanged(node.id, value: .string(text), previous: node.value)]
        )
    }

    /// Find the element and get a live handle to it, re-observing once if the snapshot was stale.
    private func resolve(
        _ query: ElementQuery,
        intent: RobotIntent,
        context: ActionContext
    ) async throws -> (UIElementNode, AXElement) {
        let adjusted = effectiveQuery(query, for: intent)
        var state = await context.snapshot()
        var match = context.finder.findOne(adjusted, in: state)

        if match == nil {
            // A stale snapshot is the single most common reason a lookup fails: the window
            // opened, or the view changed, since the last observation. One targeted re-read is
            // much cheaper than failing and forcing the caller to retry the whole intent.
            context.logger.debug("ax-executor", "target not in snapshot, re-observing", [
                "query": adjusted.describedText,
            ])
            state = try await context.environment.refreshState(scopeFor(adjusted, state: state))
            match = context.finder.findOne(adjusted, in: state)
        }

        guard let match else {
            throw RobotError.elementNotFound(query: adjusted.describedText, searched: state.elements.count)
        }

        // Two candidates that score almost identically mean the query was ambiguous, and acting
        // on a coin flip is worse than reporting it. This is the guard against the classic
        // failure where a robot presses the wrong one of two "Delete" buttons.
        let all = context.finder.find(adjusted, in: state)
        if all.count > 1, adjusted.index == nil {
            let runnerUp = all[1]
            if match.score - runnerUp.score < 0.04 {
                throw RobotError.ambiguousMatch(
                    query: adjusted.describedText,
                    candidates: all.prefix(4).map { "\($0.element.compactDescription) @\(String(format: "%.2f", $0.score))" }
                )
            }
        }

        guard let element = await provider.resolve(match.element.id) else {
            throw RobotError.elementNotFound(
                query: "\(adjusted.describedText) (matched \(match.element.compactDescription) but its handle could not be resolved)",
                searched: state.elements.count
            )
        }

        return (match.element, element)
    }

    /// The narrowest re-observation that could contain the target.
    private func scopeFor(_ query: ElementQuery, state: ComputerState) -> ObserveScope {
        if let windowID = query.windowID { return .window(windowID) }
        if let appID = query.applicationID {
            if let app = state.application(appID), let bundle = app.bundleIdentifier {
                return .application(.bundleIdentifier(bundle))
            }
            return .application(.name(appID.rawValue))
        }
        return .frontmostWindow
    }
}
