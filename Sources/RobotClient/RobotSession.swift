import Foundation
import RobotEngine
import RobotIPC
import RobotKit

/// How a caller wants the robot reached.
public enum RobotExecutionPreference: Sendable, Hashable {
    /// Prefer the daemon; fall back to embedded, saying so out loud.
    case auto
    /// Daemon or nothing.
    case daemon
    /// In-process, without probing for a daemon at all.
    case embedded
}

/// A connected robot plus how it was reached.
public struct RobotSession: Sendable {
    public let robot: any RobotControlling
    public let mode: RobotExecutionMode
    /// The single line a caller should show when the mode was not what was asked for.
    ///
    /// Nil when the outcome matched the preference. A caller that ignores this is the thing this
    /// design exists to prevent: debugging against an embedded runtime while believing you are
    /// talking to the daemon costs hours, and the cure is one line of output.
    public let warning: String?
    /// Present when the daemon was reached.
    public let handshake: HelloResult?

    public func shutdown() async {
        await robot.shutdown()
    }
}

/// Chooses between the daemon and an in-process robot.
///
/// The rule, stated once: **the mode is never switched silently.** `auto` falls back, and says
/// so; `daemon` fails rather than falling back; `embedded` never probes. Anything else — a
/// silent downgrade, a retry that quietly changes what you are talking to — makes a whole class
/// of confusion possible for no benefit.
public enum RobotSessionFactory {

    /// The exact wording of the fallback notice. A constant so the CLI, the GUI and the tests
    /// cannot disagree about it.
    public static let embeddedFallbackWarning = "no daemon — running embedded"

    public struct Options: Sendable {
        public var preference: RobotExecutionPreference
        public var socketPath: String
        public var clientName: String
        public var clientVersion: String
        public var capabilities: Set<ClientCapability>
        public var reconnect: RobotConnection.ReconnectPolicy
        /// Used only when the embedded path is taken.
        public var embeddedConfiguration: RobotConfiguration
        /// Puts a risky action in front of a human.
        ///
        /// One handler for both modes. Embedded, it is called directly; over the daemon, the
        /// same question arrives as an `approval.request` and this answers it. Writing the
        /// prompt once is the point — two implementations drift, and the one that drifts is the
        /// one a person reads before allowing something irreversible.
        public var approvalHandler: (@Sendable (ApprovalRequest) async -> ApprovalDecision)?

        public init(
            preference: RobotExecutionPreference = .auto,
            socketPath: String = SocketLocation.defaultSocketPath,
            clientName: String,
            clientVersion: String = "0.3.0",
            capabilities: Set<ClientCapability> = [.events],
            reconnect: RobotConnection.ReconnectPolicy = RobotConnection.ReconnectPolicy(),
            embeddedConfiguration: RobotConfiguration = RobotConfiguration(),
            approvalHandler: (@Sendable (ApprovalRequest) async -> ApprovalDecision)? = nil
        ) {
            self.preference = preference
            self.socketPath = socketPath
            self.clientName = clientName
            self.clientVersion = clientVersion
            self.capabilities = capabilities
            self.reconnect = reconnect
            self.embeddedConfiguration = embeddedConfiguration
            self.approvalHandler = approvalHandler
        }
    }

    public static func connect(_ options: Options, logger: RobotLogger = .disabled) async throws -> RobotSession {
        switch options.preference {
        case .embedded:
            // No probe at all: asking for embedded is asking not to involve a daemon.
            return RobotSession(
                robot: try await makeEmbedded(options, logger: logger),
                mode: .embedded, warning: nil, handshake: nil
            )

        case .daemon:
            // No fallback. A caller that asked for the daemon wants to know when it is absent,
            // not to be quietly given something else.
            let remote = try await makeRemote(options, logger: logger)
            return RobotSession(robot: remote.robot, mode: .daemon, warning: nil, handshake: remote.handshake)

        case .auto:
            do {
                let remote = try await makeRemote(options, logger: logger)
                return RobotSession(robot: remote.robot, mode: .daemon, warning: nil, handshake: remote.handshake)
            } catch let error as RobotClientError {
                // Only *absence* falls back. A daemon that is present and refusing us — wrong
                // protocol version, unauthorized signature — is a real problem, and turning it
                // into a silent embedded run would hide exactly the thing worth seeing.
                guard case .daemonUnavailable = error else { throw error }
                logger.info("client", "no daemon; using an in-process robot", [
                    "socket": options.socketPath,
                    "detail": error.description,
                ])
                return RobotSession(
                    robot: try await makeEmbedded(options, logger: logger),
                    mode: .embedded,
                    warning: embeddedFallbackWarning,
                    handshake: nil
                )
            }
        }
    }

    private static func makeRemote(
        _ options: Options,
        logger: RobotLogger
    ) async throws -> (robot: RemoteRobot, handshake: HelloResult) {
        let connection = RobotConnection(
            configuration: RobotConnection.Configuration(
                socketPath: options.socketPath,
                clientName: options.clientName,
                clientVersion: options.clientVersion,
                capabilities: options.capabilities,
                reconnect: options.reconnect
            ),
            logger: logger
        )
        let remote = RemoteRobot(connection: connection, logger: logger)
        // Installed before the handshake: the daemon may ask the moment it learns this client
        // declared the `approval` capability, and a prompt that arrives before the handler is in
        // place would be refused.
        if let handler = options.approvalHandler {
            await remote.onApprovalRequest { payload in
                await handler(payload.asApprovalRequest).wireForm
            }
        }
        let handshake = try await remote.connect()
        return (remote, handshake)
    }

    private static func makeEmbedded(_ options: Options, logger: RobotLogger) async throws -> LocalRobot {
        var configuration = options.embeddedConfiguration
        if let handler = options.approvalHandler {
            configuration.approvalHandler = handler
        }
        return LocalRobot(robot: try await Robot.bootstrap(configuration))
    }
}
