import Foundation
import RobotKit

/// Handshake, sent by the client as the first message on every connection.
public struct HelloParams: Sendable, Hashable, Codable {
    /// Human-readable client name, for the daemon's log and for the approval router.
    public var client: String
    public var clientVersion: String
    public var protocolVersion: Int
    /// What this client can do for the daemon. `"approval"` declares it can put a decision in
    /// front of a human; `"events"` that it wants the change stream.
    public var capabilities: Set<ClientCapability>

    public init(
        client: String,
        clientVersion: String,
        protocolVersion: Int = ProtocolVersion.current,
        capabilities: Set<ClientCapability> = []
    ) {
        self.client = client
        self.clientVersion = clientVersion
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        client = try container.decode(String.self, forKey: .client)
        clientVersion = try container.decode(String.self, forKey: .clientVersion)
        // A client that omits the version is asserting the current one. Defaulting rather than
        // rejecting keeps a minimal hand-written client working.
        protocolVersion = try container.decode(Int.self, forKey: .protocolVersion, default: ProtocolVersion.current)
        capabilities = try container.decode(Set<ClientCapability>.self, forKey: .capabilities, default: [])
    }
}

public enum ClientCapability: String, Sendable, Hashable, Codable, CaseIterable {
    /// This client can present an approval prompt to a human and return their answer.
    case approval
    /// This client wants `event.*` notifications.
    case events
    /// This client is interactive — a GUI or a CLI attached to a terminal. Used to rank
    /// approval routing: a windowed app outranks a background script.
    case interactive
}

public struct HelloResult: Sendable, Hashable, Codable {
    public var protocolVersion: Int
    public var daemonVersion: String
    /// Identifies this connection in the daemon's logs.
    public var sessionID: String
    /// The access profile in force. Clients display it; a red indicator when it is not `guarded`
    /// is the point of sending it.
    public var accessProfile: String
    public var permissions: [PermissionStatus]
    /// Methods this daemon build actually implements, so a newer client can degrade rather than
    /// discover gaps one failed call at a time. Client-to-daemon only.
    public var methods: [String]
    /// Methods this daemon may send *to* the client — today, `approval.request`.
    ///
    /// Separate from `methods` because they answer different questions: one is what a client may
    /// call, the other is what it must be ready to be asked. A client that declared the
    /// `approval` capability and finds this empty knows the daemon will never take it up on it.
    public var requests: [String]

    public init(
        protocolVersion: Int = ProtocolVersion.current,
        daemonVersion: String,
        sessionID: String,
        accessProfile: String,
        permissions: [PermissionStatus] = [],
        methods: [String] = RobotMethod.clientMethods.map(\.rawValue),
        requests: [String] = []
    ) {
        self.protocolVersion = protocolVersion
        self.daemonVersion = daemonVersion
        self.sessionID = sessionID
        self.accessProfile = accessProfile
        self.permissions = permissions
        self.methods = methods
        self.requests = requests
    }

    /// Written out because synthesized decoding ignores initializer defaults: a daemon built
    /// before `requests` existed sends a handshake without it, and a newer client must still be
    /// able to read it.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try container.decode(Int.self, forKey: .protocolVersion)
        daemonVersion = try container.decode(String.self, forKey: .daemonVersion)
        sessionID = try container.decode(String.self, forKey: .sessionID)
        accessProfile = try container.decode(String.self, forKey: .accessProfile)
        permissions = try container.decode([PermissionStatus].self, forKey: .permissions, default: [])
        methods = try container.decode([String].self, forKey: .methods, default: [])
        requests = try container.decode([String].self, forKey: .requests, default: [])
    }
}

/// What the daemon can and cannot do about a goal it has no local answer for.
///
/// Reported rather than assumed: "the robot could not do it" and "the robot could not ask" are
/// different sentences, and a client that cannot tell them apart will blame the wrong thing. All
/// three fields are needed to say which is true — a key can be present while the profile forbids
/// using it, and a profile can allow it while no key exists.
public struct ReasoningStatus: Sendable, Hashable, Codable {
    /// A provider is configured and answered that it can be reached.
    public var available: Bool
    /// `anthropic`, or `unavailable` when nothing is configured. Never a credential.
    public var provider: String
    /// The model the provider would use, when it has one.
    public var model: String?
    /// Whether the access profile permits escalating at all.
    public var allowedByProfile: Bool
    /// The ceiling the gateway will not propose past, whatever a model returns.
    public var maximumProposedRisk: String

    public init(
        available: Bool = false,
        provider: String = "unavailable",
        model: String? = nil,
        allowedByProfile: Bool = false,
        maximumProposedRisk: String = "low"
    ) {
        self.available = available
        self.provider = provider
        self.model = model
        self.allowedByProfile = allowedByProfile
        self.maximumProposedRisk = maximumProposedRisk
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            available: try container.decode(Bool.self, forKey: .available, default: false),
            provider: try container.decode(String.self, forKey: .provider, default: "unavailable"),
            model: try container.decodeIfPresent(String.self, forKey: .model),
            allowedByProfile: try container.decode(Bool.self, forKey: .allowedByProfile, default: false),
            maximumProposedRisk: try container.decode(String.self, forKey: .maximumProposedRisk, default: "low")
        )
    }

    public var describedText: String {
        guard allowedByProfile else { return "external reasoning is off for this profile" }
        guard available else { return "no reasoning provider is configured" }
        return "\(provider)\(model.map { " (\($0))" } ?? ""), proposals capped at \(maximumProposedRisk)"
    }
}

public struct DaemonInfoResult: Sendable, Hashable, Codable {
    public var daemonVersion: String
    public var protocolVersion: Int
    public var processIdentifier: Int32
    public var startedAt: Date
    public var uptimeSeconds: Double
    public var accessProfile: String
    /// True when the daemon started in safe mode after repeated crashes: the socket is up but
    /// event observation and autonomous work are off.
    public var isSafeMode: Bool
    public var connectedClients: Int
    public var applicationCount: Int
    public var windowCount: Int
    public var elementCount: Int
    public var generation: UInt64
    public var permissions: [PermissionStatus]
    /// Whether this daemon can escalate a goal it cannot resolve locally, and to what.
    public var reasoning: ReasoningStatus

    public init(
        daemonVersion: String,
        protocolVersion: Int = ProtocolVersion.current,
        processIdentifier: Int32,
        startedAt: Date,
        uptimeSeconds: Double,
        accessProfile: String,
        isSafeMode: Bool = false,
        connectedClients: Int = 0,
        applicationCount: Int = 0,
        windowCount: Int = 0,
        elementCount: Int = 0,
        generation: UInt64 = 0,
        permissions: [PermissionStatus] = [],
        reasoning: ReasoningStatus = ReasoningStatus()
    ) {
        self.daemonVersion = daemonVersion
        self.protocolVersion = protocolVersion
        self.processIdentifier = processIdentifier
        self.startedAt = startedAt
        self.uptimeSeconds = uptimeSeconds
        self.accessProfile = accessProfile
        self.isSafeMode = isSafeMode
        self.connectedClients = connectedClients
        self.applicationCount = applicationCount
        self.windowCount = windowCount
        self.elementCount = elementCount
        self.generation = generation
        self.permissions = permissions
        self.reasoning = reasoning
    }

    /// Written out because synthesized decoding ignores initializer defaults. Every field with
    /// a documented default is genuinely optional on the wire.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            daemonVersion: try container.decode(String.self, forKey: .daemonVersion),
            protocolVersion: try container.decode(Int.self, forKey: .protocolVersion, default: ProtocolVersion.current),
            processIdentifier: try container.decode(Int32.self, forKey: .processIdentifier, default: 0),
            startedAt: try container.decode(Date.self, forKey: .startedAt, default: Date()),
            uptimeSeconds: try container.decode(Double.self, forKey: .uptimeSeconds, default: 0),
            accessProfile: try container.decode(String.self, forKey: .accessProfile, default: "unknown"),
            isSafeMode: try container.decode(Bool.self, forKey: .isSafeMode, default: false),
            connectedClients: try container.decode(Int.self, forKey: .connectedClients, default: 0),
            applicationCount: try container.decode(Int.self, forKey: .applicationCount, default: 0),
            windowCount: try container.decode(Int.self, forKey: .windowCount, default: 0),
            elementCount: try container.decode(Int.self, forKey: .elementCount, default: 0),
            generation: try container.decode(UInt64.self, forKey: .generation, default: 0),
            permissions: try container.decode([PermissionStatus].self, forKey: .permissions, default: []),
            reasoning: try container.decode(ReasoningStatus.self, forKey: .reasoning, default: ReasoningStatus())
        )
    }
}

public struct ShutdownParams: Sendable, Hashable, Codable {
    /// Let in-flight work finish before exiting.
    public var graceful: Bool
    public var reason: String?

    public init(graceful: Bool = true, reason: String? = nil) {
        self.graceful = graceful
        self.reason = reason
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        graceful = try container.decode(Bool.self, forKey: .graceful, default: true)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
    }
}

/// For methods that take or return nothing. An explicit empty object rather than an absent
/// payload, so every response has the same shape and clients need no special case.
public struct EmptyPayload: Sendable, Hashable, Codable {
    public init() {}
}
