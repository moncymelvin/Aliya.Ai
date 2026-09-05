import ApplicationServices
import Foundation
import RobotKit

/// Tier 5 executor: choose a menu item by path.
///
/// Sits at the accessibility tier because that is what it uses, but it is the most *structured*
/// way to drive an application that has no adapter: a menu path is a stable, published contract
/// that survives redesigns, window sizes and localisation far better than a button's position or
/// even its label. Where an application exposes a capability through its menus, this is usually
/// the right way to reach it.
public struct MenuActionExecutor: ActionExecutor {
    public let identifier = "menu"
    public let tier: ExecutionTier = .accessibilityAction

    private let navigator: MenuNavigator
    private let permissions: PermissionManager

    public init(navigator: MenuNavigator = MenuNavigator(), permissions: PermissionManager = PermissionManager()) {
        self.navigator = navigator
        self.permissions = permissions
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard case .selectMenuItem(let selector, let path) = intent, !path.isEmpty else { return nil }
        guard permissions.hasMinimumPermissions else { return nil }
        guard let application = WorkspaceReader.application(matching: selector) else {
            return ExecutorBid(confidence: 0.1, detail: "application not running: \(selector)")
        }

        // Resolved during the bid, not during execution, so the approval prompt names the item
        // that will actually be chosen. "File → Export" resolving to "File → Export All…" is a
        // different action, and a person should see that before saying yes rather than after.
        guard let resolved = try? navigator.resolve(application: application, path: path) else {
            return ExecutorBid(
                confidence: 0.2,
                detail: "menu path did not resolve: \(path.joined(separator: " → "))"
            )
        }
        navigator.dismissOpenMenus(application: application)

        let target = resolved.resolution.target
        return ExecutorBid(
            confidence: resolved.resolution.confidence,
            detail: "menu \(resolved.resolution.describedText) in \(application.localizedName)",
            resolvedTarget: target.map { "menu item \"\($0.title)\" in \(application.localizedName)" },
            riskAdjustment: target.map { Self.risk(ofMenuItem: $0.title) }
        )
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        guard case .selectMenuItem(let selector, let path) = intent else {
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
        try permissions.requireAccessibility()
        try await context.control.checkpoint()

        guard let application = WorkspaceReader.application(matching: selector) else {
            throw RobotError.applicationNotFound(selector.description)
        }

        // Re-resolved here rather than carried over from the bid. The bid ran before approval;
        // menus change with the application's state, and the engine's own revalidation compares
        // the *description* of the target, not a stale element handle.
        //
        // Resolved without opening anything on screen, which works for the overwhelming majority
        // of menu items and is invisible to the user.
        //
        // A handful of items cannot be activated this way *or* any other synthetic way. Chrome's
        // "Allow JavaScript from Apple Events" accepts the press, reports success and stays off —
        // and so does Apple's own System Events click, which is the tell: Chrome is deliberately
        // requiring a real human click for a setting that grants scripting access. That is
        // correct of Chrome, and no amount of opening menus first changes it. `openingMenus` on
        // the navigator remains available for applications that genuinely need their menu shown.
        let (resolution, element) = try navigator.resolve(application: application, path: path)

        do {
            try AXBridge.perform(element, action: kAXPressAction)
        } catch {
            navigator.dismissOpenMenus(application: application)
            throw error
        }

        return ActionOutcome(
            detail: "selected \(resolution.describedText) in \(application.localizedName)",
            output: .text(resolution.describedText),
            confidence: resolution.confidence
        )
    }

    /// Raise the risk when the item's own words say what it does.
    ///
    /// A menu press is a medium-risk action in general, but "Move to Trash", "Delete" and "Quit"
    /// are not the same as "Zoom". Reading the title is a weak signal — deliberately so, since a
    /// wrong guess here only ever asks a human — but it is far better than treating every menu
    /// item as equivalent.
    static func risk(ofMenuItem title: String) -> RiskLevel {
        let lowered = title.lowercased()
        let destructive = [
            "delete", "move to trash", "erase", "remove", "clear", "reset", "revert",
            "discard", "uninstall", "sign out", "log out", "empty trash",
        ]
        if destructive.contains(where: lowered.contains) { return .high }
        let outward = ["send", "publish", "post", "submit", "share", "commit", "push", "deploy", "print"]
        if outward.contains(where: lowered.contains) { return .high }
        let notable = ["quit", "close all", "save as", "export", "import", "install", "update"]
        if notable.contains(where: lowered.contains) { return .medium }
        return .medium
    }
}
