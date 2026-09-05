import Foundation

/// What an adapter claims it can do for its application.
public struct AdapterCapabilities: Sendable, Codable, Hashable {
    public var canObserve: Bool
    public var canOpenFiles: Bool
    public var canRunProject: Bool
    public var canBuildProject: Bool
    public var canReadDocument: Bool
    public var canExecuteCommands: Bool
    public var canNavigate: Bool
    public var supportedIntents: [String]
    public var notes: String?

    public init(
        canObserve: Bool = false,
        canOpenFiles: Bool = false,
        canRunProject: Bool = false,
        canBuildProject: Bool = false,
        canReadDocument: Bool = false,
        canExecuteCommands: Bool = false,
        canNavigate: Bool = false,
        supportedIntents: [String] = [],
        notes: String? = nil
    ) {
        self.canObserve = canObserve
        self.canOpenFiles = canOpenFiles
        self.canRunProject = canRunProject
        self.canBuildProject = canBuildProject
        self.canReadDocument = canReadDocument
        self.canExecuteCommands = canExecuteCommands
        self.canNavigate = canNavigate
        self.supportedIntents = supportedIntents
        self.notes = notes
    }
}

/// Application-specific knowledge, kept out of the core.
///
/// An adapter is what lets the robot skip the UI entirely: it knows that "run this project"
/// means `xcodebuild` rather than hunting for a Run button, or that opening a folder in an
/// editor is a CLI invocation rather than a File > Open dialog. That is the mechanism behind
/// the spec's rule to prefer deterministic tools.
///
/// Adapters are addressed by the engine through `AdapterActionExecutor`, so they never need to
/// know about tiers or approval — they only answer "can I, and how".
public protocol ApplicationAdapter: Sendable {
    var identifier: String { get }
    /// Bundle identifiers this adapter serves. Empty means it decides via `canHandle`.
    var supportedBundleIdentifiers: [String] { get }

    func capabilities() -> AdapterCapabilities

    /// Whether this adapter applies to a given application.
    func canHandle(_ application: ApplicationNode) -> Bool

    /// Whether the adapter is usable right now — its CLI exists, its bridge is connected.
    func isAvailable() async -> Bool

    /// Can this adapter carry out the intent? `nil` means no.
    func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid?

    func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome

    /// Adapter-specific observation — a build status, a page URL, a running task list — that the
    /// generic accessibility walk cannot see.
    func observe(_ scope: ObserveScope) async throws -> [StateUpdate]
}

public extension ApplicationAdapter {
    var supportedBundleIdentifiers: [String] { [] }

    func canHandle(_ application: ApplicationNode) -> Bool {
        guard let bundle = application.bundleIdentifier else { return false }
        return supportedBundleIdentifiers.contains(bundle)
    }

    func isAvailable() async -> Bool { true }

    func observe(_ scope: ObserveScope) async throws -> [StateUpdate] { [] }
}

/// Holds the registered adapters and answers "who handles this".
public actor AdapterRegistry {
    private var adapters: [any ApplicationAdapter] = []
    private let logger: RobotLogger

    public init(logger: RobotLogger = .disabled) {
        self.logger = logger
    }

    public func register(_ adapter: any ApplicationAdapter) {
        adapters.append(adapter)
        logger.debug("adapters", "registered", ["id": adapter.identifier])
    }

    public func register(_ newAdapters: [any ApplicationAdapter]) {
        for adapter in newAdapters { register(adapter) }
    }

    public func all() -> [any ApplicationAdapter] { adapters }

    public func adapter(withIdentifier identifier: String) -> (any ApplicationAdapter)? {
        adapters.first { $0.identifier == identifier }
    }

    /// Adapters that handle an application, most specific first.
    ///
    /// A generic fallback declares no bundle identifiers, so sorting by "declares specific
    /// bundles" puts real adapters ahead of it without any explicit priority field.
    public func adapters(for application: ApplicationNode) -> [any ApplicationAdapter] {
        adapters
            .filter { $0.canHandle(application) }
            .sorted { lhs, rhs in
                let lhsSpecific = !lhs.supportedBundleIdentifiers.isEmpty
                let rhsSpecific = !rhs.supportedBundleIdentifiers.isEmpty
                if lhsSpecific != rhsSpecific { return lhsSpecific }
                return lhs.identifier < rhs.identifier
            }
    }

    public func capabilitiesReport() -> [(id: String, capabilities: AdapterCapabilities)] {
        adapters.map { (id: $0.identifier, capabilities: $0.capabilities()) }
    }
}
