import AppKit
import Foundation
import RobotAdapters
import RobotIPC
import RobotKit
import RobotMacOS
import RobotRealtime
import RobotReasoning
import RobotSkills

/// How to build a robot.
public struct RobotConfiguration: Sendable {
    /// Where the skill and action-log database lives.
    public var databasePath: String
    /// Where the structured JSONL log is written. Nil disables the file sink.
    public var logFilePath: String?
    public var logLevel: LogLevel
    public var logToConsole: Bool
    /// How much of the machine this robot is allowed to touch.
    ///
    /// The single source of truth for the auto-approval threshold, the tier floor, whether shell
    /// commands are available, and the rate limits. `guarded` by default, and that default is
    /// the point: out of the box, this software will read the screen and focus windows on its
    /// own, and will ask before it types, presses, or runs anything.
    public var accessProfile: AccessProfile
    /// The highest risk the robot may act on without asking.
    ///
    /// A view onto `accessProfile`, so that a caller adjusting the threshold and the safety
    /// layer reading it can never disagree.
    public var autoApproveUpTo: RiskLevel {
        get { accessProfile.autoApproveUpTo }
        set { accessProfile.setAutoApproveUpTo(newValue) }
    }
    /// Escalation handler for anything above the threshold. Nil means "deny".
    public var approvalHandler: (@Sendable (ApprovalRequest) async -> ApprovalDecision)?
    /// The lowest executor tier the engine may fall back to.
    public var deepestPermittedTier: ExecutionTier {
        get { accessProfile.deepestPermittedTier }
        set { accessProfile.deepestPermittedTier = newValue }
    }
    /// External reasoning. Nil disables escalation entirely.
    public var reasoningProvider: (any ReasoningProvider)?
    public var reasoningPolicy: ReasoningGateway.Policy
    public var accessibilityConfiguration: AccessibilityPerceptionProvider.Configuration
    /// Whether to subscribe to system events at startup.
    public var startEventObservation: Bool
    /// How many state events remain replayable.
    ///
    /// Bounds memory and defines how far behind a client may fall before it is told to
    /// re-snapshot rather than handed a partial replay.
    public var stateHistoryLimit: Int
    /// Limits on persistent shell sessions.
    public var terminalConfiguration: TerminalSessionRegistry.Configuration
    /// How text is recognised when the robot has to read pixels.
    public var ocrConfiguration: OCREngine.Configuration
    /// Extra sinks attached to the robot's own logger.
    ///
    /// How the daemon streams `event.log` to clients: it needs records as they are written, and
    /// polling `recentLogs` would both miss records and re-deliver them.
    public var additionalLogSinks: [any LogSink]

    public init(
        databasePath: String = SkillStore.defaultDatabasePath(),
        logFilePath: String? = RobotConfiguration.defaultLogPath(),
        logLevel: LogLevel = .info,
        logToConsole: Bool = false,
        accessProfile: AccessProfile = .guarded,
        autoApproveUpTo: RiskLevel? = nil,
        approvalHandler: (@Sendable (ApprovalRequest) async -> ApprovalDecision)? = nil,
        deepestPermittedTier: ExecutionTier? = nil,
        reasoningProvider: (any ReasoningProvider)? = nil,
        reasoningPolicy: ReasoningGateway.Policy = ReasoningGateway.Policy(),
        accessibilityConfiguration: AccessibilityPerceptionProvider.Configuration = .init(),
        terminalConfiguration: TerminalSessionRegistry.Configuration = .init(),
        ocrConfiguration: OCREngine.Configuration = .init(),
        startEventObservation: Bool = true,
        stateHistoryLimit: Int = 800,
        additionalLogSinks: [any LogSink] = []
    ) {
        self.databasePath = databasePath
        self.logFilePath = logFilePath
        self.logLevel = logLevel
        self.logToConsole = logToConsole
        self.accessProfile = accessProfile
        if let autoApproveUpTo { self.accessProfile.setAutoApproveUpTo(autoApproveUpTo) }
        if let deepestPermittedTier { self.accessProfile.deepestPermittedTier = deepestPermittedTier }
        self.approvalHandler = approvalHandler
        self.reasoningProvider = reasoningProvider
        self.reasoningPolicy = reasoningPolicy
        self.accessibilityConfiguration = accessibilityConfiguration
        self.terminalConfiguration = terminalConfiguration
        self.ocrConfiguration = ocrConfiguration
        self.startEventObservation = startEventObservation
        self.stateHistoryLimit = stateHistoryLimit
        self.additionalLogSinks = additionalLogSinks
    }

    public static func defaultLogPath() -> String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("AIRobot/robot.jsonl").path
    }
}

/// The robot.
///
/// This is the entire public surface, and it is deliberately small — seven primitives plus
/// control and task entry points. The spec warns against hundreds of tiny APIs, and the reason
/// is not tidiness: every public method is a contract that skills, plans and callers can depend
/// on, and a large surface makes the semantic layer beneath it impossible to change.
///
/// Everything interesting happens behind these seven calls.
public actor Robot {
    public let runtime: RobotRuntime
    public let engine: ActionEngine
    public let control: RobotControl
    public let skillStore: SkillStore
    public let adapters: AdapterRegistry
    /// The local safety floor. Exposed so the daemon can report the profile in force and so a
    /// host application can show it; not so anything can widen it from a socket.
    public let safety: LocalSafetyFloor
    /// Open shell sessions. Reading from one is perception, not action, so it does not go
    /// through the engine — but it does go through the same `Robot`.
    public let terminals: TerminalSessionRegistry
    /// Reading text off the screen. Exposed so a caller can ask directly — `airobot read` — and
    /// so the realtime subsystem can share one recogniser.
    public let ocr: OCRPerceptionProvider
    public nonisolated let logger: RobotLogger
    public nonisolated let permissions: PermissionManager
    public nonisolated let logBuffer: RingBufferLogSink

    private let skillRunner: SkillRunner
    private let orchestrator: TaskOrchestrator
    /// Held so the robot can report what it would escalate to. Consulting it is the
    /// orchestrator's job; describing it is a question any client may ask.
    private let gateway: ReasoningGateway
    /// Background goals. Owned here so a task outlives the client that asked for it.
    public let tasks: TaskCoordinator
    private let coordinator: PerceptionCoordinator
    private let accessibility: AccessibilityPerceptionProvider
    private let finder: SemanticElementFinder
    private var isObserving = false
    /// The realtime loop, when one is running. At most one per robot: two capture pipelines on
    /// the same screen is twice the cost for the same frames.
    private var realtime: RealtimeController?

    private init(
        runtime: RobotRuntime,
        engine: ActionEngine,
        control: RobotControl,
        skillStore: SkillStore,
        skillRunner: SkillRunner,
        adapters: AdapterRegistry,
        safety: LocalSafetyFloor,
        terminals: TerminalSessionRegistry,
        ocr: OCRPerceptionProvider,
        orchestrator: TaskOrchestrator,
        gateway: ReasoningGateway,
        tasks: TaskCoordinator,
        coordinator: PerceptionCoordinator,
        accessibility: AccessibilityPerceptionProvider,
        finder: SemanticElementFinder,
        logger: RobotLogger,
        permissions: PermissionManager,
        logBuffer: RingBufferLogSink
    ) {
        self.runtime = runtime
        self.engine = engine
        self.control = control
        self.skillStore = skillStore
        self.skillRunner = skillRunner
        self.adapters = adapters
        self.safety = safety
        self.terminals = terminals
        self.ocr = ocr
        self.orchestrator = orchestrator
        self.gateway = gateway
        self.tasks = tasks
        self.coordinator = coordinator
        self.accessibility = accessibility
        self.finder = finder
        self.logger = logger
        self.permissions = permissions
        self.logBuffer = logBuffer
    }

    // MARK: - Construction

    /// Build and wire a robot.
    ///
    /// The composition root: every dependency is constructed here and injected, which is why no
    /// component below has to reach for a singleton or know how the others are configured. It is
    /// also the one place to read to understand how the pieces fit together.
    public static func bootstrap(_ configuration: RobotConfiguration = RobotConfiguration()) async throws -> Robot {
        // --- Logging -------------------------------------------------------------------
        let ringBuffer = RingBufferLogSink(capacity: 4000)
        var sinks: [any LogSink] = [ringBuffer]
        if configuration.logToConsole { sinks.append(ConsoleLogSink()) }
        if let path = configuration.logFilePath, let fileSink = JSONLinesLogSink(url: URL(fileURLWithPath: path)) {
            sinks.append(fileSink)
        }
        sinks.append(contentsOf: configuration.additionalLogSinks)
        let logger = RobotLogger(minimumLevel: configuration.logLevel, sinks: sinks)

        // Before the first record is written, not after: the redactor has to know this machine's
        // secrets *before* anything can log one. See `SecretBootstrap`.
        SecretBootstrap.registerEnvironmentSecrets(logger: logger)

        logger.info("bootstrap", "starting robot", [
            "database": configuration.databasePath,
            "autoApprove": "\(configuration.autoApproveUpTo)",
            "floor": "\(configuration.deepestPermittedTier)",
        ])

        // --- Core services -------------------------------------------------------------
        let permissions = PermissionManager(logger: logger)
        let control = RobotControl(logger: logger)
        let finder = SemanticElementFinder(logger: logger)
        let graph = StateGraph(logger: logger, historyLimit: configuration.stateHistoryLimit)

        // --- Perception ----------------------------------------------------------------
        let accessibility = AccessibilityPerceptionProvider(
            configuration: configuration.accessibilityConfiguration,
            logger: logger,
            permissions: permissions
        )
        let workspace = WorkspacePerceptionProvider(logger: logger)
        // Constructed but never consulted on a normal path: the tier ordering in `ActionEngine`
        // reaches it only after every structured executor has declined. Screen recording is not
        // requested here either — the provider reports itself unavailable until the user grants
        // it, which is the correct behaviour for a permission most users should never need.
        let ocr = OCRPerceptionProvider(
            engine: OCREngine(configuration: configuration.ocrConfiguration, logger: logger),
            permissions: permissions,
            logger: logger
        )
        let axObserver = AXEventObserver(logger: logger)

        let runtime = RobotRuntime(
            graph: graph,
            accessibility: accessibility,
            workspace: workspace,
            control: control,
            finder: finder,
            logger: logger
        )

        // --- Safety --------------------------------------------------------------------
        // Anything above the auto-approval threshold goes to the host's handler; with no
        // handler, it is denied. Denial is the correct default for software that can type into
        // whatever is on screen.
        let escalation: any ApprovalPolicy = configuration.approvalHandler.map {
            DelegatedApprovalPolicy(identifier: "host", handler: $0)
        } ?? DelegatedApprovalPolicy(identifier: "deny-by-default") { request in
            .denied(reason: "no approval handler is configured; \(request.risk) actions are refused")
        }
        let approval = SessionApprovalPolicy(
            automaticBelow: configuration.autoApproveUpTo,
            escalation: escalation,
            logger: logger
        )

        // --- Action ---------------------------------------------------------------------
        let processRunner = ProcessRunner(logger: logger)
        let launcher = ApplicationLauncher(logger: logger)
        let input = InputSynthesizer(logger: logger)

        let adapters = AdapterRegistry(logger: logger)
        await adapters.register([
            TerminalAdapter(runner: processRunner),
            EditorAdapter(runner: processRunner, launcher: launcher, logger: logger),
            XcodeAdapter(runner: processRunner, launcher: launcher, logger: logger),
            GenericProjectAdapter(runner: processRunner, logger: logger),
            BrowserAdapter(logger: logger),
            VSCodeAdapter(runner: processRunner, logger: logger),
            SimulatorAdapter(runner: processRunner, logger: logger),
        ])

        // The safety floor is built with the robot, not attached to it afterwards. There is no
        // window in which the engine exists without one.
        let safety = LocalSafetyFloor(profile: configuration.accessProfile, logger: logger)

        let terminals = TerminalSessionRegistry(
            configuration: configuration.terminalConfiguration, logger: logger
        )
        await terminals.start()

        let engine = ActionEngine(
            environment: runtime,
            approvalPolicy: approval,
            safetyPolicy: safety,
            logger: logger,
            deepestPermittedTier: configuration.deepestPermittedTier
        )
        // Registration order is irrelevant — the engine sorts by tier — but listing them in
        // tier order keeps the hierarchy visible at the call site.
        await engine.register([
            ApplicationLifecycleExecutor(launcher: launcher),
            SynchronizationExecutor(),
            AdapterActionExecutor(registry: adapters, logger: logger),
            ShellCommandExecutor(runner: processRunner),
            TerminalSessionExecutor(registry: terminals),
            MenuActionExecutor(permissions: permissions),
            AccessibilityActionExecutor(provider: accessibility, permissions: permissions),
            OCRTargetingExecutor(provider: ocr, input: input, permissions: permissions, logger: logger),
            VisualControlExecutor(control: control, permissions: permissions, logger: logger),
            InputFallbackExecutor(input: input, launcher: launcher, permissions: permissions),
        ])

        // --- Skills & reasoning ----------------------------------------------------------
        let skillStore = try await SkillStore(databasePath: configuration.databasePath, logger: logger)
        let skillRunner = SkillRunner(engine: engine, store: skillStore, logger: logger)

        // A profile that does not permit talking to an external service does not get a provider,
        // whatever the configuration says. Enforced by *not constructing* the thing rather than
        // by checking a flag on the way in: there is then no code path that reaches the network.
        let reasoningProvider: any ReasoningProvider = configuration.accessProfile.allowsExternalReasoning
            ? (configuration.reasoningProvider ?? UnavailableReasoningProvider())
            : UnavailableReasoningProvider()
        if !configuration.accessProfile.allowsExternalReasoning, configuration.reasoningProvider != nil {
            logger.notice("bootstrap", "external reasoning disabled by the access profile", [
                "profile": configuration.accessProfile.name,
            ])
        }

        // The gateway's own ceilings are narrowed to the profile's as well: a profile that will
        // not shell out must not let a model propose shelling out either.
        var reasoningPolicy = configuration.reasoningPolicy
        reasoningPolicy.allowShellCommands =
            reasoningPolicy.allowShellCommands && configuration.accessProfile.allowsShellCommands
        reasoningPolicy.maximumProposedRisk = min(
            reasoningPolicy.maximumProposedRisk, configuration.accessProfile.maximumProposedRisk
        )

        let gateway = ReasoningGateway(
            provider: reasoningProvider,
            policy: reasoningPolicy,
            finder: finder,
            logger: logger
        )

        let orchestrator = TaskOrchestrator(
            engine: engine,
            runtime: runtime,
            skillStore: skillStore,
            skillRunner: skillRunner,
            parser: IntentParser(logger: logger),
            gateway: gateway,
            logger: logger
        )

        let coordinator = PerceptionCoordinator(
            runtime: runtime,
            accessibility: accessibility,
            workspace: workspace,
            axObserver: axObserver,
            logger: logger
        )

        let robot = Robot(
            runtime: runtime, engine: engine, control: control, skillStore: skillStore,
            skillRunner: skillRunner, adapters: adapters, safety: safety, terminals: terminals, ocr: ocr,
            orchestrator: orchestrator, gateway: gateway,
            tasks: TaskCoordinator(logger: logger), coordinator: coordinator,
            accessibility: accessibility, finder: finder, logger: logger,
            permissions: permissions, logBuffer: ringBuffer
        )

        if configuration.startEventObservation {
            // Started regardless of accessibility. The workspace half — applications launching,
            // quitting and coming to the front — needs no permission at all, and withholding it
            // because the accessibility half cannot run leaves the daemon blind to things it
            // could see perfectly well.
            await robot.startObserving()
            if !permissions.hasMinimumPermissions {
                logger.warning("bootstrap", "observing without accessibility; window and element detail unavailable", [
                    "advice": permissions.responsibleProcessAdvice(),
                ])
            }
        }

        logger.info("bootstrap", "robot ready", [
            "executors": "\(await engine.registeredExecutors().count)",
            "adapters": "\(await adapters.all().count)",
            "reasoning": gateway.providerIdentifier,
        ])

        return robot
    }

    // MARK: - Lifecycle

    public func startObserving() async {
        guard !isObserving else { return }
        isObserving = true
        await coordinator.start()
    }

    public func stopObserving() async {
        guard isObserving else { return }
        isObserving = false
        await coordinator.stop()
    }

    public func shutdown() async {
        await stopObserving()
        // Before the store closes: every session is a live shell, and leaving one behind means
        // leaving a process holding a pty after the robot that owns it has gone.
        await terminals.stop()
        await stopRealtime()
        await skillStore.close()
        logger.info("robot", "shut down")
    }

    // MARK: - Realtime perception

    /// Start watching the screen at frame rate.
    ///
    /// Separate from `startObserving`, which is the event-driven accessibility path and costs
    /// almost nothing. This one runs a capture pipeline and is measured in percentages of a CPU
    /// core, so it is started deliberately, for as long as a task needs it, and stopped after.
    public func startRealtime(
        _ configuration: RealtimeController.Configuration,
        processors: [any FrameProcessor] = []
    ) async throws -> RealtimeController {
        if let existing = realtime { await existing.stop() }
        let controller = RealtimeController(
            configuration: configuration, processors: processors, logger: logger
        )
        try await controller.start()
        realtime = controller
        return controller
    }

    public func stopRealtime() async {
        guard let realtime else { return }
        await realtime.stop()
        self.realtime = nil
    }

    public func realtimeController() -> RealtimeController? { realtime }

    /// The realtime loop as a compact wire summary — the most a peer ever gets of it.
    ///
    /// Frames never leave the daemon; a strategic consumer gets counts, tracked objects and
    /// latency percentiles, which is what "is anything happening" and "is the loop keeping up"
    /// actually need. Reported inactive when no session runs, rather than erroring: absence is
    /// the ordinary state.
    public func realtimeStatus() async -> RealtimeStatusResult {
        guard let realtime else { return RealtimeStatusResult(active: false) }
        let world = realtime.currentState()
        let metrics = realtime.currentMetrics()
        return RealtimeStatusResult(
            active: true,
            framesProcessed: metrics.framesProcessed,
            framesDropped: metrics.framesDropped,
            changeRatio: world.changeRatio,
            stableFrames: world.stableFrames,
            objects: world.objects.map { object in
                RealtimeStatusResult.TrackedObjectSummary(
                    id: object.id, kind: object.kind, frame: object.frame,
                    velocityX: object.velocity.x, velocityY: object.velocity.y
                )
            },
            p50LoopMilliseconds: metrics.endToEndMilliseconds.count > 0
                ? metrics.endToEndMilliseconds.p50 : nil,
            p95LoopMilliseconds: metrics.endToEndMilliseconds.count > 0
                ? metrics.endToEndMilliseconds.p95 : nil
        )
    }

    /// An actual image of the screen, downscaled and PNG-encoded.
    ///
    /// This is the one read whose content redaction cannot touch — pixels carry whatever was on
    /// screen — so it exists for the rare visual situation nothing structured can describe, and
    /// every surface that exposes it keeps it off by default. `focusedWindow` and `window`
    /// targets resolve to the window's on-screen rectangle, which needs no window-server number.
    public func captureScreen(
        _ target: CaptureTarget, maximumLongestEdge: Int
    ) async throws -> ScreenCaptureResult {
        let capturer = ScreenCapturer(permissions: permissions)

        let resolved: CaptureTarget
        switch target {
        case .display, .region:
            resolved = target
        case .focusedWindow, .window:
            var state = await runtime.snapshot()
            if state.windows.isEmpty || state.focusedWindow == nil {
                state = (try? await runtime.refreshState(.applicationsAndWindows)) ?? state
            }
            let windowID: WindowID?
            if case .window(let id) = target { windowID = id } else { windowID = state.focusedWindow }
            guard let windowID, let window = state.windows[windowID], let frame = window.frame else {
                throw RobotError.windowNotFound(windowID?.rawValue ?? "no focused window")
            }
            resolved = .region(frame)
        }

        let frame = try await capturer.capture(resolved)
        let (data, width, height) = try Self.encodePNG(
            frame.image, maximumLongestEdge: max(64, min(2048, maximumLongestEdge))
        )
        logger.notice("screen", "captured an image of the screen", [
            "target": "\(target)",
            "pixels": "\(width)x\(height)",
            "bytes": "\(data.count)",
        ])
        return ScreenCaptureResult(
            pngBase64: data.base64EncodedString(),
            pixelWidth: width,
            pixelHeight: height,
            region: frame.region
        )
    }

    /// Downscale and encode. ImageIO, no AppKit drawing — this can run off the main thread.
    private static func encodePNG(
        _ image: CGImage, maximumLongestEdge: Int
    ) throws -> (data: Data, width: Int, height: Int) {
        var output = image
        let longest = max(image.width, image.height)
        if longest > maximumLongestEdge {
            let scale = Double(maximumLongestEdge) / Double(longest)
            let width = max(1, Int(Double(image.width) * scale))
            let height = max(1, Int(Double(image.height) * scale))
            let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            context?.interpolationQuality = .high
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            if let scaled = context?.makeImage() { output = scaled }
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, "public.png" as CFString, 1, nil
        ) else {
            throw RobotError.internalError("could not create a PNG encoder")
        }
        CGImageDestinationAddImage(destination, output, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw RobotError.internalError("PNG encoding failed")
        }
        return (data as Data, output.width, output.height)
    }

    /// Where the pointer is, in global screen coordinates. A diagnostic.
    public nonisolated func mouseLocation() -> RobotPoint {
        InputSynthesizer().mouseLocation()
    }

    // MARK: - Reading the screen

    /// Recognise the text in a window, or in a rectangle of the screen.
    ///
    /// Reading, so it does not go through the engine. It is still the most expensive thing the
    /// robot can do and needs a permission most users should never have to grant, so nothing
    /// calls it speculatively.
    public func readScreen(_ target: CaptureTarget) async throws -> TextRecognitionResult {
        switch target {
        case .region(let rect):
            return try await ocr.recognize(region: rect)

        case .focusedWindow, .window:
            // A window has to be known before it can be captured, and a freshly started robot
            // knows nothing. Refreshing here rather than making every caller remember to is the
            // difference between an API that works and one that works second time.
            var state = await runtime.snapshot()
            if state.windows.isEmpty || state.focusedWindow == nil {
                state = (try? await runtime.refreshState(.applicationsAndWindows)) ?? state
            }
            let windowID: WindowID?
            if case .window(let id) = target { windowID = id } else { windowID = state.focusedWindow }
            guard let windowID, let window = state.windows[windowID] else {
                throw RobotError.windowNotFound(windowID?.rawValue ?? "no focused window")
            }
            return try await ocr.recognize(window: window, element: nil, force: true)

        case .display(let index):
            guard let screen = NSScreen.screens.indices.contains(index) ? NSScreen.screens[index] : nil else {
                throw RobotError.invalidArgument("no display at index \(index)")
            }
            let frame = screen.frame
            return try await ocr.recognize(region: RobotRect(
                x: frame.minX, y: frame.minY, width: frame.width, height: frame.height
            ))
        }
    }

    /// What the robot can escalate to when it has no local answer, if anything.
    ///
    /// Read from the gateway that would actually be consulted, not from the configuration that
    /// was requested: a provider present in the configuration but disallowed by the profile is
    /// reported as disallowed, because that is what a caller will experience.
    public func reasoningStatus() async -> ReasoningStatus {
        let allowed = await safety.currentProfile().allowsExternalReasoning
        let reachable = allowed ? await gateway.isAvailable() : false
        return ReasoningStatus(
            available: reachable,
            provider: gateway.providerIdentifier,
            model: gateway.providerDescription,
            allowedByProfile: allowed,
            maximumProposedRisk: "\(gateway.maximumProposedRisk)"
        )
    }

    /// Run one skill deliberately, by identifier.
    ///
    /// This is how a candidate ever becomes trusted. Candidates are never selected automatically —
    /// that is the whole point of the status — so without a way for a person to say "try this
    /// one", a proposed skill would sit unproven forever. Running it here records the outcome
    /// like any other run, and two clean runs are what promote it.
    public func runSkill(id: String, goal: String? = nil) async throws -> TaskResult {
        guard let skill = try await skillStore.skill(id: id) else {
            throw RobotError.invalidArgument("no skill with id \(id)")
        }
        let taskID = UUID().uuidString
        let started = Date()
        let record = await skillRunner.run(
            skill, goal: goal ?? skill.name, environment: runtime, taskID: taskID
        )
        return TaskResult(
            goal: goal ?? skill.name,
            taskID: taskID,
            success: record.succeeded,
            strategy: .storedSkill,
            results: record.stepResults,
            skillRun: record,
            error: record.succeeded ? nil : .conditionNotMet(record.detail),
            duration: Date().timeIntervalSince(started),
            trace: ["ran skill \"\(skill.name)\" v\(skill.version) [\(skill.status.rawValue)] deliberately"]
        )
    }

    // MARK: - Simulators

    /// Every simulator this machine has. A read.
    public func simulators() async throws -> [SimulatorDevice] {
        try await SimulatorAdapter(logger: logger).devices()
    }

    /// Applications installed on a simulator. A read.
    public func simulatorApplications(device: String? = nil) async throws -> [SimulatorApplication] {
        let adapter = SimulatorAdapter(logger: logger)
        return try await adapter.installedApplications(on: adapter.resolveDevice(device))
    }

    /// Recent simulator log output. A read, and redacted like every other captured output.
    public func simulatorLog(device: String? = nil, lastSeconds: Int = 60) async throws -> String {
        let adapter = SimulatorAdapter(logger: logger)
        return try await adapter.log(on: adapter.resolveDevice(device), lastSeconds: lastSeconds)
    }

    // MARK: - Editors

    /// What the editor is currently working on. A read.
    public func editorWorkspace() async throws -> EditorWorkspaceState {
        try await VSCodeAdapter(logger: logger).workspace()
    }

    // MARK: - Browser

    /// The tabs a supported browser has open. A read.
    public func browserTabs() async throws -> [BrowserTab] {
        try await browserAdapter().tabs()
    }

    /// One page's structured state. A read, and the thing that makes web control structural.
    public func browserPage(_ tab: BrowserTabID? = nil) async throws -> BrowserPageState {
        try await browserAdapter().page(tab)
    }

    /// What the robot can currently do with a browser, and what would change that.
    public func browserAccess() async -> (browser: String, level: BrowserAccessLevel, advice: String?) {
        await browserAdapter().access()
    }

    private func browserAdapter() -> BrowserAdapter {
        // Constructed rather than looked up: the registry answers "who can do this intent", which
        // is a different question from "give me the browser adapter's own reads".
        BrowserAdapter(logger: logger)
    }

    // MARK: - Menus

    /// What is directly inside a menu path, without selecting anything.
    ///
    /// Reading, so it does not go through the engine: nothing changes by looking. Selecting is an
    /// intent (`selectMenuItem`) and passes the same approval, safety and audit path as every
    /// other action.
    public func describeMenu(
        _ selector: ApplicationSelector,
        path: [String] = []
    ) async throws -> [MenuItemDescriptor] {
        try permissions.requireAccessibility()
        guard let application = WorkspaceReader.application(matching: selector) else {
            throw RobotError.applicationNotFound(selector.description)
        }
        return try MenuNavigator(logger: logger).describe(application: application, path: path)
    }

    // MARK: - Terminal sessions

    /// Read from an open session. Perception, not action — nothing changes by looking.
    public func readTerminal(_ id: TerminalSessionID, since cursor: Int? = nil) async throws -> TerminalOutput {
        try await terminals.read(id, since: cursor)
    }

    public func terminalSessions() async -> [TerminalSessionInfo] {
        await terminals.list()
    }

    // MARK: - Primitives

    /// Re-read the world within a scope.
    public func observe(_ scope: ObserveScope = .frontmostWindow) async throws -> ComputerState {
        try await runtime.refreshState(scope)
    }

    /// The world as last observed, with no system calls.
    public func getState() async -> ComputerState {
        await runtime.snapshot()
    }

    /// Resolve a semantic query against the current state.
    ///
    /// Observes first when the state is empty, so a caller's first `find` works without them
    /// having to know to call `observe` beforehand.
    public func find(_ query: ElementQuery) async throws -> [ElementMatch] {
        var state = await runtime.snapshot()
        if state.elements.isEmpty {
            state = try await runtime.refreshState(.frontmostWindow)
        }
        return finder.find(query, in: state)
    }

    public func find(_ phrase: String) async throws -> [ElementMatch] {
        try await find(ElementQuery.parse(phrase))
    }

    /// Carry out an intent. Never throws: the failure is the result.
    public func perform(_ intent: RobotIntent, taskID: String? = nil) async -> ActionResult {
        let result = await engine.perform(intent, taskID: taskID)
        try? await skillStore.logAction(result, taskID: taskID)
        return result
    }

    /// Perform an intent while barring named executors from bidding.
    ///
    /// One honest use: a JavaScript-driven web app (YouTube, say) whose links accept an `AXPress`
    /// and report success without navigating, because the page's real behaviour lives in a click
    /// handler that a synthesized accessibility action does not fire. Excluding the accessibility
    /// tier there lets the press fall to a real hardware click, which the page does honour. This
    /// is a narrowing, not a widening — the safety floor, approval and verification are unchanged.
    public func perform(
        _ intent: RobotIntent, excludingExecutors excluded: Set<String>, taskID: String? = nil
    ) async -> ActionResult {
        let result = await engine.perform(intent, taskID: taskID, excludingExecutors: excluded)
        try? await skillStore.logAction(result, taskID: taskID)
        return result
    }

    public func waitFor(_ condition: StateCondition, timeout: TimeInterval = 30) async -> ActionResult {
        await perform(.waitFor(condition, timeout: timeout))
    }

    public func launch(_ application: ApplicationSelector) async -> ActionResult {
        await perform(.launchApplication(application))
    }

    public func focus(_ application: ApplicationSelector) async -> ActionResult {
        await perform(.focusApplication(application))
    }

    // MARK: - Tasks

    /// Accomplish a goal, choosing a strategy locally first. Blocks until it is done.
    public func run(goal: String, allowExternalReasoning: Bool = true) async -> TaskResult {
        await orchestrator.run(goal: goal, allowExternalReasoning: allowExternalReasoning)
    }

    /// Begin a goal in the background and return its identifier immediately.
    ///
    /// The work is owned by the robot, not by the caller: a client that disconnects, quits or is
    /// interrupted does not abort a build that is halfway through.
    @discardableResult
    public func startTask(
        goal: String,
        allowExternalReasoning: Bool = true,
        originSessionID: String? = nil
    ) async -> String {
        // One identity, minted here and shared by the coordinator and the orchestrator, so the
        // id a caller is handed is the id its result and its events carry.
        let taskID = UUID().uuidString
        let orchestrator = self.orchestrator
        let coordinator = self.tasks
        return await tasks.start(goal: goal, originSessionID: originSessionID, taskID: taskID) {
            await orchestrator.run(
                goal: goal, allowExternalReasoning: allowExternalReasoning, taskID: taskID,
                progress: { message, result in
                    await coordinator.reportProgress(taskID, message: message, actionResult: result)
                }
            )
        }
    }

    /// Wait for a task's outcome. The timeout bounds the wait, never the task.
    public func awaitTask(_ taskID: String, timeout: TimeInterval? = nil) async throws -> TaskResult {
        try await tasks.awaitResult(taskID, timeout: timeout)
    }

    public func cancelTask(_ taskID: String) async {
        await tasks.cancel(taskID)
    }

    public func taskSummaries() async -> [TaskSummary] {
        await tasks.summaries()
    }

    // MARK: - Control

    public func pause() async { await control.pause() }
    public func resume() async { await control.resume() }
    public func emergencyStop(reason: String = "user pressed stop") async { await control.stop(reason: reason) }
    public func resetControl() async { await control.reset() }
    public func controlMode() async -> RobotControl.Mode { await control.currentMode() }

    // MARK: - Introspection

    public func permissionStatuses() -> [PermissionStatus] {
        permissions.coreStatuses()
    }

    /// The registered executors, in the order the engine will try them.
    public func executorSummary() async -> [ExecutorSummary] {
        await engine.registeredExecutors().map { ExecutorSummary(id: $0.id, tier: $0.tier) }
    }

    public func adapterSummary() async -> [AdapterSummary] {
        await adapters.capabilitiesReport().map { AdapterSummary(id: $0.id, capabilities: $0.capabilities) }
    }

    public func recentEvents(limit: Int = 50) async -> [StateEvent] {
        await runtime.recentEvents(limit: limit)
    }

    /// Events after a generation, for a subscriber catching up.
    public func events(since generation: UInt64) async -> [StateEvent] {
        await runtime.changes(since: generation)
    }

    public func currentGeneration() async -> UInt64 {
        await runtime.currentGeneration()
    }

    public func oldestReplayableGeneration() async -> UInt64 {
        await runtime.oldestRetainedGeneration()
    }

    /// Progress and completion of background tasks.
    public func taskEvents() async -> AsyncStream<TaskEventPayload> {
        await tasks.events()
    }

    /// `nonisolated` because the ring buffer has its own lock: a debug UI polling for log lines
    /// should never have to queue behind a tree walk on the actor.
    public nonisolated func recentLogs(limit: Int = 200, minimumLevel: LogLevel = .debug) -> [LogEvent] {
        logBuffer.events(limit: limit, minimumLevel: minimumLevel)
    }

    public func stateEvents() async -> AsyncStream<StateEvent> {
        await runtime.stateEvents()
    }

    public func stateEventBatches() async -> AsyncStream<[StateEvent]> {
        await runtime.stateEventBatches()
    }
}

/// A registered executor, for the debug surface.
///
/// A named struct rather than a tuple: `ForEach` needs `Identifiable`, and a tuple cannot
/// conform to anything.
public struct ExecutorSummary: Identifiable, Sendable, Hashable {
    public let id: String
    public let tier: ExecutionTier
}

public struct AdapterSummary: Identifiable, Sendable, Hashable {
    public let id: String
    public let capabilities: AdapterCapabilities
}

/// Open the Accessibility pane of System Settings.
///
/// Re-exported from `RobotEngine` so a UI layer can offer the button without importing the
/// macOS module and, with it, the whole accessibility surface.
@MainActor
public func openAccessibilitySettings() {
    PermissionManager.openSettings(for: .accessibility)
}
