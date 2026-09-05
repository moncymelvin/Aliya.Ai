import Foundation
import RobotKit

/// Tier 1 executor: application lifecycle and document opening through Launch Services.
///
/// Everything here is a single native call with a definite answer. That is what earns it the top
/// tier — there is no ambiguity about whether it worked, and no UI was involved.
public struct ApplicationLifecycleExecutor: ActionExecutor {
    public let identifier = "application-lifecycle"
    public let tier: ExecutionTier = .nativeAPI

    private let launcher: ApplicationLauncher

    public init(launcher: ApplicationLauncher) {
        self.launcher = launcher
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        switch intent {
        case .launchApplication(let selector):
            guard let bundle = WorkspaceReader.locateApplicationBundle(for: selector) else {
                // Bidding low rather than not at all: a lower tier has no better chance here,
                // and a bid that fails produces a precise "application not found" instead of
                // the engine's generic "no executor available".
                return ExecutorBid(confidence: 0.2, detail: "no installed bundle found for \(selector)")
            }
            return ExecutorBid(
                confidence: 1.0,
                detail: "NSWorkspace.openApplication(\(bundle.lastPathComponent))",
                resolvedTarget: bundle.path
            )

        case .focusApplication(let selector):
            guard let info = WorkspaceReader.application(matching: selector) else {
                return ExecutorBid(confidence: 0.2, detail: "\(selector) is not running")
            }
            return ExecutorBid(confidence: 1.0, detail: "activate \(info.localizedName)", resolvedTarget: info.localizedName)

        case .quitApplication(let selector, let force):
            guard let info = WorkspaceReader.application(matching: selector) else { return nil }
            return ExecutorBid(
                confidence: 1.0,
                detail: force ? "forceTerminate \(info.localizedName)" : "terminate \(info.localizedName)",
                resolvedTarget: info.localizedName,
                riskAdjustment: force ? .high : .medium
            )

        case .hideApplication(let selector):
            guard let info = WorkspaceReader.application(matching: selector) else { return nil }
            return ExecutorBid(confidence: 1.0, detail: "hide \(info.localizedName)", resolvedTarget: info.localizedName)

        case .openFile(let path, let application):
            let expanded = (path as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else {
                return ExecutorBid(confidence: 0.1, detail: "path does not exist: \(expanded)")
            }
            return ExecutorBid(
                confidence: application == nil ? 0.9 : 1.0,
                detail: "open \(expanded)\(application.map { " with \($0)" } ?? " with default handler")",
                resolvedTarget: expanded
            )

        case .openURL(let string, let application):
            return ExecutorBid(
                confidence: 1.0,
                detail: "open \(string)\(application.map { " in \($0)" } ?? "")",
                resolvedTarget: string
            )

        case .openProject:
            // Deliberately not claimed, and the reason is worth stating: `open` on a directory
            // hands it to Finder, which is not what "open my project" means. An editor adapter
            // opens it as a *workspace*, through the editor's own CLI.
            //
            // The engine sorts by tier before confidence, and this executor is tier 1 — so a weak
            // bid here would still beat a confident one from an adapter at tier 2, and quietly
            // open a Finder window instead. Where a lower tier is the wrong tool, the answer is
            // not to bid low; it is not to bid.
            return nil

        default:
            return nil
        }
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        try await context.control.checkpoint()

        switch intent {
        case .launchApplication(let selector):
            let info = try await launcher.launch(selector)
            return ActionOutcome(
                detail: "launched \(info.localizedName) (pid \(info.processIdentifier))",
                output: .text(info.localizedName)
            )

        case .focusApplication(let selector):
            let info = try await launcher.focus(selector)
            return ActionOutcome(detail: "focused \(info.localizedName)", output: .text(info.localizedName))

        case .quitApplication(let selector, let force):
            let detail = try await launcher.quit(selector, force: force)
            return ActionOutcome(detail: detail)

        case .hideApplication(let selector):
            return ActionOutcome(detail: try await launcher.hide(selector))

        case .openFile(let path, let application):
            let detail = try await launcher.open(paths: [path], with: application)
            return ActionOutcome(detail: detail, output: .text(path))

        case .openURL(let string, let application):
            let detail = try await launcher.open(url: string, with: application)
            return ActionOutcome(detail: detail, output: .text(string))

        default:
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
    }
}
