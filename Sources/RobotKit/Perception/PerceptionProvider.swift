import Foundation

/// What a perception provider is able to tell us about.
public struct PerceptionCapabilities: Sendable, Codable, Hashable {
    public var observesApplications: Bool
    public var observesWindows: Bool
    public var observesElementTree: Bool
    public var observesText: Bool
    /// True when the provider pushes changes instead of requiring a poll. Providers that can
    /// push are strongly preferred — the spec's "do not constantly poll" rule is implemented by
    /// preferring these and by using polling only as a backstop.
    public var supportsSubscription: Bool
    /// Whether this provider needs a privacy permission the user might not have granted.
    public var requiredPermissions: [RobotPermissionKind]
    /// Rough cost of one full `observe`, for schedulers deciding how often to call it.
    public var observationCost: ObservationCost

    public init(
        observesApplications: Bool = false,
        observesWindows: Bool = false,
        observesElementTree: Bool = false,
        observesText: Bool = false,
        supportsSubscription: Bool = false,
        requiredPermissions: [RobotPermissionKind] = [],
        observationCost: ObservationCost = .moderate
    ) {
        self.observesApplications = observesApplications
        self.observesWindows = observesWindows
        self.observesElementTree = observesElementTree
        self.observesText = observesText
        self.supportsSubscription = supportsSubscription
        self.requiredPermissions = requiredPermissions
        self.observationCost = observationCost
    }
}

public enum ObservationCost: String, Sendable, Codable, Hashable, Comparable, CaseIterable {
    case cheap      // sub-millisecond, e.g. reading the frontmost app
    case moderate   // milliseconds, e.g. one window's tree
    case expensive  // hundreds of ms, e.g. every window of a large app
    case veryExpensive // seconds, e.g. a screen capture and OCR pass

    private var order: Int {
        switch self {
        case .cheap: return 0
        case .moderate: return 1
        case .expensive: return 2
        case .veryExpensive: return 3
        }
    }

    public static func < (lhs: ObservationCost, rhs: ObservationCost) -> Bool { lhs.order < rhs.order }
}

/// A source of knowledge about the computer.
///
/// Every provider normalizes into the same `StateUpdate` vocabulary, which is what allows the
/// accessibility tree, a browser's DOM and an OCR pass to feed one state graph without the rest
/// of the system knowing the difference — beyond the `Provenance` each node carries.
public protocol PerceptionProvider: Sendable {
    var identifier: String { get }
    var source: PerceptionSource { get }

    func capabilities() -> PerceptionCapabilities

    /// Whether this provider can run right now (permissions granted, bridge connected).
    func isAvailable() async -> Bool

    /// Read the world within a scope and return normalized updates.
    func observe(_ scope: ObserveScope) async throws -> [StateUpdate]

    /// Begin pushing updates. Providers that cannot push return an empty stream and rely on
    /// `observe`.
    func startObserving() async throws -> AsyncStream<StateUpdate>

    func stopObserving() async
}

public extension PerceptionProvider {
    func startObserving() async throws -> AsyncStream<StateUpdate> {
        AsyncStream { $0.finish() }
    }

    func stopObserving() async {}
}
