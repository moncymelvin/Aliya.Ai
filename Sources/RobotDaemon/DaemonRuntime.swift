import Darwin
import Foundation
import RobotEngine
import RobotIPC
import RobotKit
import RobotMacOS
import RobotReasoning

/// How to start the daemon.
public struct DaemonConfiguration: Sendable {
    /// Name of the socket entry in the LaunchAgent plist.
    public var activatedSocketName: String
    /// Path to bind when launchd did not hand us a socket. Development and tests only.
    public var socketPath: String
    public var lockPath: String
    public var databasePath: String
    public var logFilePath: String?
    public var logLevel: LogLevel
    public var logToConsole: Bool
    /// Team ID to pin peers to. Nil selects the development policy, which accepts unsigned
    /// binaries from the same user — necessary because `swift run` produces unsigned output.
    public var pinnedTeamIdentifier: String?
    public var maximumConnections: Int
    public var handshakeTimeout: TimeInterval
    /// Subscribe to system events at startup.
    ///
    /// On by default now that the daemon serves `event.*`: a daemon that does not observe has
    /// nothing to publish, and a client subscribing to silence cannot tell that from a quiet
    /// machine.
    public var startEventObservation: Bool
    /// Replayable state-event history depth.
    public var stateHistoryLimit: Int
    /// Which access profile the daemon enforces.
    ///
    /// Set here, where the daemon is started, and read-only over the protocol. A client that
    /// could widen the safety envelope from the socket would make the envelope a suggestion —
    /// and the socket is the side that untrusted content eventually reaches.
    public var accessProfile: AccessProfile
    /// Whether the daemon may consult an external model when it has no local answer.
    ///
    /// Off is a supported way to run: the robot is local-first and a daemon with no provider
    /// simply reports that it could not resolve a goal, which is the honest outcome. When on, a
    /// provider is only constructed if a credential exists *and* the access profile allows it.
    public var reasoningEnabled: Bool
    /// Model to ask for, when a provider is constructed. Nil takes the provider's default.
    public var reasoningModel: String?
    /// A file of canned reasoning answers, used instead of a model.
    ///
    /// For testing the escalation path deterministically and without a network. Its use is
    /// logged at notice level and reported over the protocol as the `scripted` provider, so
    /// nothing can mistake a canned answer for a model's. See `ScriptedReasoningProvider`.
    public var reasoningScriptPath: String?
    /// How long an approval prompt may go unanswered before it is denied.
    ///
    /// Denied, never allowed. Long enough for a person to read the prompt and decide; short
    /// enough that a client whose window is behind three others does not block the robot for
    /// the rest of the day.
    public var approvalTimeoutSeconds: Int

    public init(
        activatedSocketName: String = "Control",
        socketPath: String = SocketPath.defaultSocketPath(),
        lockPath: String = SocketPath.defaultLockPath(),
        databasePath: String = SkillStorePaths.default,
        logFilePath: String? = RobotConfiguration.defaultLogPath(),
        logLevel: LogLevel = .info,
        logToConsole: Bool = false,
        pinnedTeamIdentifier: String? = nil,
        maximumConnections: Int = 32,
        handshakeTimeout: TimeInterval = 10,
        startEventObservation: Bool = true,
        stateHistoryLimit: Int = 800,
        accessProfile: AccessProfile = .guarded,
        reasoningEnabled: Bool = true,
        reasoningModel: String? = nil,
        reasoningScriptPath: String? = nil,
        approvalTimeoutSeconds: Int = 30
    ) {
        self.activatedSocketName = activatedSocketName
        self.socketPath = socketPath
        self.lockPath = lockPath
        self.databasePath = databasePath
        self.logFilePath = logFilePath
        self.logLevel = logLevel
        self.logToConsole = logToConsole
        self.pinnedTeamIdentifier = pinnedTeamIdentifier
        self.maximumConnections = maximumConnections
        self.handshakeTimeout = handshakeTimeout
        self.startEventObservation = startEventObservation
        self.stateHistoryLimit = stateHistoryLimit
        self.accessProfile = accessProfile
        self.reasoningEnabled = reasoningEnabled
        self.reasoningModel = reasoningModel
        self.reasoningScriptPath = reasoningScriptPath
        self.approvalTimeoutSeconds = approvalTimeoutSeconds
    }

    /// The peer policy this configuration implies.
    public var peerPolicy: PeerIdentityPolicy {
        let uid = UInt32(getuid())
        guard let team = pinnedTeamIdentifier else {
            return .development(userIdentifier: uid)
        }
        return .pinned(userIdentifier: uid, teamIdentifier: team)
    }

    public var requirementText: String? {
        pinnedTeamIdentifier.map { "anchor apple generic and certificate leaf[subject.OU] = \"\($0)\"" }
    }
}

/// Indirection so the daemon can name the default database without importing RobotSkills.
public enum SkillStorePaths {
    public static let `default` = SocketPath.defaultDirectory().appendingPathComponent("robot.sqlite").path
}

/// Owns the daemon's process-level lifecycle: the lock, the listening socket, the backend, and
/// an orderly shutdown.
public actor DaemonRuntime {

    public static let version = "0.2.0"

    private let configuration: DaemonConfiguration
    private let logger: RobotLogger
    private let lock: SingleInstanceLock?
    private let server: SocketServer
    private let facts: DaemonFacts
    private let broker: EventBroker?
    private let approvals: ApprovalRouter?
    private var robot: Robot?
    private var isShuttingDown = false
    private var shutdownContinuations: [CheckedContinuation<Void, Never>] = []
    private var signalSources: [DispatchSourceSignal] = []

    private init(
        configuration: DaemonConfiguration,
        logger: RobotLogger,
        lock: SingleInstanceLock?,
        server: SocketServer,
        facts: DaemonFacts,
        broker: EventBroker?,
        approvals: ApprovalRouter?,
        robot: Robot?
    ) {
        self.configuration = configuration
        self.logger = logger
        self.lock = lock
        self.server = server
        self.facts = facts
        self.broker = broker
        self.approvals = approvals
        self.robot = robot
    }

    // MARK: - Start

    /// Start with a real robot behind it.
    public static func start(_ configuration: DaemonConfiguration = DaemonConfiguration()) async throws -> DaemonRuntime {
        let logger = makeLogger(configuration)

        // Attached before the robot is built, then pointed at the broker once one exists. The
        // logger is constructed inside `Robot.bootstrap`, so there is no later opportunity.
        let relay = EventRelayLogSink()

        // Built before the robot, for the same reason: the robot's approval policy closes over
        // it at bootstrap. A daemon has no host process to ask, so the question goes out over
        // the socket to whichever client can reach a human — see `ApprovalRouter`.
        let approvals = ApprovalRouter(
            timeout: .seconds(configuration.approvalTimeoutSeconds), logger: logger
        )

        var robotConfiguration = RobotConfiguration(
            databasePath: configuration.databasePath,
            logFilePath: configuration.logFilePath,
            logLevel: configuration.logLevel,
            logToConsole: configuration.logToConsole
        )
        robotConfiguration.accessProfile = configuration.accessProfile
        robotConfiguration.startEventObservation = configuration.startEventObservation
        robotConfiguration.stateHistoryLimit = configuration.stateHistoryLimit
        robotConfiguration.additionalLogSinks = [relay]
        robotConfiguration.approvalHandler = { request in
            await approvals.decide(request)
        }

        // The one place the daemon can reach an external model — and the credential is resolved
        // here, from the keychain, rather than read from the environment the daemon inherited.
        // A profile that forbids external reasoning gets no provider at all: `Robot.bootstrap`
        // enforces that too, but not constructing it here means the key is never even fetched.
        if configuration.reasoningEnabled, configuration.accessProfile.allowsExternalReasoning {
            var provider: (any ReasoningProvider)?
            if let path = configuration.reasoningScriptPath {
                do {
                    provider = try ScriptedReasoningProvider(contentsOf: URL(fileURLWithPath: path))
                    logger.notice("daemon", "reasoning answers come from a script, not a model", [
                        "script": path,
                    ])
                } catch {
                    FileHandle.standardError.write(Data(
                        "airobotd: could not read reasoning script \(path): \(error)\n".utf8
                    ))
                    throw error
                }
            } else {
                provider = configuration.reasoningModel.map {
                    ReasoningProviderFactory.anthropic(model: $0, logger: logger)
                } ?? ReasoningProviderFactory.anthropic(logger: logger)
            }
            robotConfiguration.reasoningProvider = provider
            logger.info("daemon", "external reasoning", [
                "provider": provider?.identifier ?? "none",
                "model": provider?.modelDescription ?? "not configured",
            ])
        } else {
            logger.info("daemon", "external reasoning off", [
                "reason": configuration.reasoningEnabled ? "profile \(configuration.accessProfile.name)" : "--no-reasoning",
            ])
        }

        let robot = try await Robot.bootstrap(robotConfiguration)
        let backend = RobotBackend(robot: robot)

        return try await start(
            configuration: configuration, backend: backend, logger: logger,
            robot: robot, logRelay: relay, approvals: approvals
        )
    }

    /// Start with a supplied backend.
    ///
    /// This is what lets the socket and peer-identity boundary be integration-tested against a
    /// real socket without also standing up accessibility permissions and a SQLite store. The
    /// socket, the identity extraction and the policy are all real in those tests; only the
    /// robot behind them is substituted.
    public static func start(
        configuration: DaemonConfiguration,
        backend: any DaemonBackend,
        logger: RobotLogger? = nil,
        robot: Robot? = nil,
        logRelay: EventRelayLogSink? = nil,
        approvals: ApprovalRouter? = nil,
        acquireLock: Bool = true,
        installSignalHandlers: Bool = true
    ) async throws -> DaemonRuntime {
        let logger = logger ?? makeLogger(configuration)

        // Before anything is written down. `Robot.bootstrap` does this too, but the daemon can be
        // started with a substituted backend and no robot at all, and its own log still needs to
        // be free of whatever the launching shell exported.
        SecretBootstrap.registerEnvironmentSecrets(logger: logger)

        let lock = acquireLock ? try SingleInstanceLock.acquire(at: configuration.lockPath) : nil

        // launchd first. It creates, binds, permissions and listens on the socket before we
        // start, so there is no stale file to reason about and no window where the socket exists
        // with the wrong mode.
        let listeningDescriptor: Int32
        let ownsDescriptor: Bool
        if let activated = try LaunchdSocket.activatedDescriptors(named: configuration.activatedSocketName),
           let first = activated.first {
            listeningDescriptor = first
            // launchd owns it; closing it on shutdown would break on-demand restart.
            ownsDescriptor = false
            logger.info("daemon", "using launchd-activated socket", [
                "name": configuration.activatedSocketName,
                "descriptors": "\(activated.count)",
            ])
        } else {
            listeningDescriptor = try SocketServer.bind(to: configuration.socketPath)
            ownsDescriptor = true
            logger.info("daemon", "bound control socket", ["path": configuration.socketPath])
        }

        let facts = DaemonFacts(
            daemonVersion: version,
            implementedMethods: DaemonFacts.implementedMethods
        )

        let broker = EventBroker(backend: backend, logger: logger, approvals: approvals)
        await broker.start()
        logRelay?.setHandler { events in
            Task { await broker.publish(logs: events) }
        }

        let server = try SocketServer(
            listeningDescriptor: listeningDescriptor,
            ownsDescriptor: ownsDescriptor,
            configuration: SocketServer.Configuration(
                policy: configuration.peerPolicy,
                requirementText: configuration.requirementText,
                maximumConnections: configuration.maximumConnections,
                handshakeTimeout: configuration.handshakeTimeout
            ),
            backend: backend,
            facts: facts,
            broker: broker,
            approvals: approvals,
            logger: logger
        )

        let runtime = DaemonRuntime(
            configuration: configuration,
            logger: logger,
            lock: lock,
            server: server,
            facts: facts,
            broker: broker,
            approvals: approvals,
            robot: robot
        )

        await facts.onShutdown { [weak runtime] graceful in
            await runtime?.shutdown(graceful: graceful)
        }
        await server.start()
        // Off in tests: the handlers set SIGINT to SIG_IGN process-wide, which would leave a
        // test runner unable to be interrupted.
        if installSignalHandlers {
            await runtime.installSignalHandlers()
        }

        logger.notice("daemon", "airobotd ready", [
            "version": version,
            "pid": "\(ProcessInfo.processInfo.processIdentifier)",
            "policy": configuration.pinnedTeamIdentifier.map { "pinned:\($0)" } ?? "development",
        ])
        return runtime
    }

    private static func makeLogger(_ configuration: DaemonConfiguration) -> RobotLogger {
        var sinks: [any LogSink] = []
        if configuration.logToConsole { sinks.append(ConsoleLogSink()) }
        if let path = configuration.logFilePath, let sink = JSONLinesLogSink(url: URL(fileURLWithPath: path)) {
            sinks.append(sink)
        }
        return RobotLogger(minimumLevel: configuration.logLevel, sinks: sinks)
    }

    // MARK: - Signals

    private func installSignalHandlers() {
        // The default disposition would terminate the process before the source could run, so it
        // has to be ignored first — the source, not the handler, is what reacts.
        for number in [SIGTERM, SIGINT, SIGPIPE] {
            signal(number, SIG_IGN)
        }

        for number in [SIGTERM, SIGINT] {
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in
                Task { await self?.shutdown(graceful: true) }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: - Shutdown

    /// Stop accepting work, let the current action finish, flush, exit.
    public func shutdown(graceful: Bool) async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        logger.notice("daemon", "shutting down", ["graceful": "\(graceful)"])

        await server.stop()
        await broker?.stop()
        if let robot {
            await robot.shutdown()
            self.robot = nil
        }
        lock?.release()

        for continuation in shutdownContinuations { continuation.resume() }
        shutdownContinuations.removeAll()
        logger.notice("daemon", "shutdown complete")
    }

    /// Suspend until the daemon has shut down.
    public func waitUntilShutdown() async {
        guard !isShuttingDown else { return }
        await withCheckedContinuation { continuation in
            shutdownContinuations.append(continuation)
        }
    }

    public func connectionCount() async -> Int {
        await server.connectionCount()
    }

    public func eventSubscriberCount() async -> Int {
        await broker?.subscriberCount() ?? 0
    }

    /// Push log records to subscribed clients.
    ///
    /// The same entry point the robot's own log relay uses; exposed so a host can forward
    /// records from elsewhere in the process.
    public func publish(logs events: [LogEvent]) async {
        await broker?.publish(logs: events)
    }

    public var isRunning: Bool { !isShuttingDown }
}
