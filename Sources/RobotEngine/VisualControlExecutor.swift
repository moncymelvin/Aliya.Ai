import Foundation
import RobotKit
import RobotMacOS
import RobotRealtime

/// Tier 7 executor: run a local visual control session.
///
/// The tier is `visualTargeting` because that is what it is — everything it does is inferred from
/// pixels — and it sits below OCR for the same reason: a recognised word is a weaker claim than
/// an accessibility label, and a tracked blob is weaker still.
///
/// Two things make this safe enough to exist. The grant, which bounds where input may go, which
/// keys may be pressed, how fast, and for how long; and the fact that the policy is **named**
/// rather than supplied. A caller — or a model — chooses from policies that are compiled into
/// this binary. It cannot write one.
public struct VisualControlExecutor: ActionExecutor {
    public let identifier = "visual-control"
    public let tier: ExecutionTier = .visualTargeting

    /// The policies this build knows how to run.
    ///
    /// A closed set on purpose. "Run this policy" where the policy is data would be arbitrary
    /// code execution with a coat of paint.
    public static let availablePolicies = ["chase-and-click", "observe"]

    private let control: RobotControl
    private let permissions: PermissionManager
    private let logger: RobotLogger

    public init(
        control: RobotControl,
        permissions: PermissionManager = PermissionManager(),
        logger: RobotLogger = .disabled
    ) {
        self.control = control
        self.permissions = permissions
        self.logger = logger
    }

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard case .beginVisualControl(let grant, let policy) = intent else { return nil }
        guard permissions.screenRecordingStatus().isGranted else { return nil }
        guard Self.availablePolicies.contains(policy) else {
            return ExecutorBid(
                confidence: 0,
                detail: "unknown policy \"\(policy)\"; this build has \(Self.availablePolicies.joined(separator: ", "))"
            )
        }
        return ExecutorBid(
            confidence: 1.0,
            detail: grant.describedText,
            resolvedTarget: grant.describedTarget,
            riskAdjustment: .high
        )
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        guard case .beginVisualControl(let grant, let policyName) = intent else {
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
        try permissions.requireScreenRecording()
        try await context.control.checkpoint()

        let policy: any ControlPolicy
        switch policyName {
        case "chase-and-click":
            policy = CompositePolicy([ChaseAndClickPolicy(), SceneSignalPolicy()])
        case "observe":
            policy = SceneSignalPolicy()
        default:
            throw RobotError.invalidArgument(
                "unknown visual control policy \"\(policyName)\"; "
                + "this build has \(Self.availablePolicies.joined(separator: ", "))"
            )
        }

        // Capture is scoped to the granted region. A session that could see outside the region it
        // may act in would be reading windows it has no business reading.
        let controller = RealtimeController(
            configuration: .init(
                capture: RealtimeCaptureConfiguration(
                    target: .region(grant.region),
                    framesPerSecond: 30,
                    // Both, and both are load-bearing. `target` decides what the window server
                    // sends — a display, because ScreenCaptureKit has no region filter — and
                    // `regionOfInterest` decides what the robot is allowed to look at, which is
                    // the region the grant names and nothing else.
                    regionOfInterest: grant.region
                )
            ),
            processors: [
                LuminanceRegionProcessor(
                    bands: [.init(name: "bright", lower: 190, upper: 255, minimumCells: 2)]
                )
            ],
            logger: logger
        )

        let session = VisualControlSession(
            grant: grant, policy: policy, controller: controller,
            control: control, logger: logger
        )
        let outcome = try await session.run()

        return ActionOutcome(
            detail: "\(policyName): \(outcome.actionsPerformed) action(s) over \(outcome.frames) frame(s)"
                + " in \(String(format: "%.1f", outcome.duration))s — \(outcome.endedBecause)"
                + (outcome.actionsRefused > 0 ? "; \(outcome.actionsRefused) refused by the grant" : ""),
            output: .text(outcome.signals.map(\.describedText).joined(separator: "\n")),
            // Never high. Everything this did was inferred from pixels, and saying so is what
            // lets a verification step treat the result with the suspicion it deserves.
            confidence: 0.6
        )
    }
}
