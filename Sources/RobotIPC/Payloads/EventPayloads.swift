import Foundation
import RobotKit

public enum EventKind: String, Sendable, Hashable, Codable, CaseIterable {
    case state
    case task
    case log
}

public struct EventsSubscribeParams: Sendable, Hashable, Codable {
    public var kinds: Set<EventKind>
    /// Resume from a known generation.
    ///
    /// The daemon replays everything after it that is still in the history ring. Omit on a first
    /// connection to start from now. This is the whole reconnect story: a client that
    /// disconnects remembers its generation and picks up exactly where it left off.
    public var sinceGeneration: UInt64?
    /// Minimum log level, for the `log` kind.
    public var minimumLogLevel: LogLevel?

    public init(
        kinds: Set<EventKind> = [.state, .task],
        sinceGeneration: UInt64? = nil,
        minimumLogLevel: LogLevel? = nil
    ) {
        self.kinds = kinds
        self.sinceGeneration = sinceGeneration
        self.minimumLogLevel = minimumLogLevel
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kinds = try container.decode(Set<EventKind>.self, forKey: .kinds, default: [.state, .task])
        sinceGeneration = try container.decodeIfPresent(UInt64.self, forKey: .sinceGeneration)
        minimumLogLevel = try container.decodeIfPresent(LogLevel.self, forKey: .minimumLogLevel)
    }
}

public struct EventsSubscribeResult: Sendable, Hashable, Codable {
    /// The generation the subscription starts from.
    public var generation: UInt64
    /// How many historical events were replayed to close the gap.
    public var replayed: Int
    /// True when the requested generation had already fallen out of the history ring, so the
    /// replay is incomplete and the client must re-snapshot. Reported here rather than as a
    /// separate `event.gap` so that the very first response already tells the truth.
    public var gapped: Bool

    public init(generation: UInt64, replayed: Int, gapped: Bool) {
        self.generation = generation
        self.replayed = replayed
        self.gapped = gapped
    }
}

public struct StateEventBatch: Sendable, Codable {
    public var events: [StateEvent]
    /// The generation after applying this batch. A client stores it and uses it to resume.
    public var generation: UInt64

    public init(events: [StateEvent], generation: UInt64) {
        self.events = events
        self.generation = generation
    }
}

/// The daemon has moved on further than the client's history can bridge.
///
/// Sent instead of silently continuing. A client that believes it is current but has missed a
/// window closing will confidently address an element that no longer exists — an explicit gap
/// costs a re-snapshot, silent divergence costs a wrong click.
public struct EventGapPayload: Sendable, Hashable, Codable {
    public var expectedGeneration: UInt64
    public var currentGeneration: UInt64
    public var reason: GapReason

    public enum GapReason: String, Sendable, Hashable, Codable {
        /// The requested generation had already been evicted from the bounded history.
        case historyEvicted
        /// The client was too slow and notifications were dropped rather than back-pressuring
        /// perception.
        case slowConsumer
        /// The daemon restarted; generations begin again.
        case daemonRestarted
    }

    public init(expectedGeneration: UInt64, currentGeneration: UInt64, reason: GapReason) {
        self.expectedGeneration = expectedGeneration
        self.currentGeneration = currentGeneration
        self.reason = reason
    }
}

public struct TaskEventPayload: Sendable, Codable {
    public var taskID: String
    public var phase: TaskPhase
    /// A line of the task's trace, as it happens.
    public var message: String?
    /// The action just completed, when the phase is `running`.
    public var actionResult: ActionResult?
    /// Present only on `finished`.
    public var result: TaskResultPayload?

    public init(
        taskID: String,
        phase: TaskPhase,
        message: String? = nil,
        actionResult: ActionResult? = nil,
        result: TaskResultPayload? = nil
    ) {
        self.taskID = taskID
        self.phase = phase
        self.message = message
        self.actionResult = actionResult
        self.result = result
    }
}

public struct LogEventBatch: Sendable, Codable {
    public var events: [LogEvent]

    public init(events: [LogEvent]) {
        self.events = events
    }
}
