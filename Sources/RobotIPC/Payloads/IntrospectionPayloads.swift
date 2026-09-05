import Foundation
import RobotKit

/// One client currently attached to the daemon.
///
/// Exists so a control surface can answer "is Claude Desktop actually connected?" from the
/// daemon's own records rather than from guesswork about processes. Identity only — never the
/// peer's credentials, environment, or anything it has asked for.
public struct ConnectedClientInfo: Sendable, Hashable, Codable {
    public var client: String
    public var clientVersion: String
    public var sessionID: String
    public var capabilities: [String]
    public var connectedAt: Date

    public init(
        client: String,
        clientVersion: String = "",
        sessionID: String = "",
        capabilities: [String] = [],
        connectedAt: Date = Date()
    ) {
        self.client = client
        self.clientVersion = clientVersion
        self.sessionID = sessionID
        self.capabilities = capabilities
        self.connectedAt = connectedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            client: try container.decode(String.self, forKey: .client, default: ""),
            clientVersion: try container.decode(String.self, forKey: .clientVersion, default: ""),
            sessionID: try container.decode(String.self, forKey: .sessionID, default: ""),
            capabilities: try container.decode([String].self, forKey: .capabilities, default: []),
            connectedAt: try container.decode(Date.self, forKey: .connectedAt, default: Date())
        )
    }
}

public struct ConnectedClientsResult: Sendable, Hashable, Codable {
    public var clients: [ConnectedClientInfo]

    public init(clients: [ConnectedClientInfo] = []) { self.clients = clients }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clients = try container.decode([ConnectedClientInfo].self, forKey: .clients, default: [])
    }
}

/// A compact account of the realtime perception loop, when one is running.
///
/// Deliberately a summary, not a frame feed: the loop runs at frame rate and its consumers are
/// strategic — "is anything moving", "how many objects", "is the scene stable" — so this is the
/// most a peer ever gets over the wire. Frames themselves never leave the daemon.
public struct RealtimeStatusResult: Sendable, Hashable, Codable {
    public struct TrackedObjectSummary: Sendable, Hashable, Codable {
        public var id: Int
        public var kind: String
        public var frame: RobotRect
        /// Points per second, screen coordinates.
        public var velocityX: Double
        public var velocityY: Double

        public init(id: Int, kind: String, frame: RobotRect, velocityX: Double = 0, velocityY: Double = 0) {
            self.id = id
            self.kind = kind
            self.frame = frame
            self.velocityX = velocityX
            self.velocityY = velocityY
        }
    }

    public var active: Bool
    public var framesProcessed: Int
    public var framesDropped: Int
    public var changeRatio: Double
    public var stableFrames: Int
    public var objects: [TrackedObjectSummary]
    /// End-to-end loop latency, milliseconds, when measured.
    public var p50LoopMilliseconds: Double?
    public var p95LoopMilliseconds: Double?

    public init(
        active: Bool = false,
        framesProcessed: Int = 0,
        framesDropped: Int = 0,
        changeRatio: Double = 0,
        stableFrames: Int = 0,
        objects: [TrackedObjectSummary] = [],
        p50LoopMilliseconds: Double? = nil,
        p95LoopMilliseconds: Double? = nil
    ) {
        self.active = active
        self.framesProcessed = framesProcessed
        self.framesDropped = framesDropped
        self.changeRatio = changeRatio
        self.stableFrames = stableFrames
        self.objects = objects
        self.p50LoopMilliseconds = p50LoopMilliseconds
        self.p95LoopMilliseconds = p95LoopMilliseconds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            active: try container.decode(Bool.self, forKey: .active, default: false),
            framesProcessed: try container.decode(Int.self, forKey: .framesProcessed, default: 0),
            framesDropped: try container.decode(Int.self, forKey: .framesDropped, default: 0),
            changeRatio: try container.decode(Double.self, forKey: .changeRatio, default: 0),
            stableFrames: try container.decode(Int.self, forKey: .stableFrames, default: 0),
            objects: try container.decode([TrackedObjectSummary].self, forKey: .objects, default: []),
            p50LoopMilliseconds: try container.decodeIfPresent(Double.self, forKey: .p50LoopMilliseconds),
            p95LoopMilliseconds: try container.decodeIfPresent(Double.self, forKey: .p95LoopMilliseconds)
        )
    }

    public var describedText: String {
        guard active else { return "no realtime session is running" }
        var line = "realtime: \(framesProcessed) frame(s), change \(String(format: "%.3f", changeRatio)), "
            + "\(stableFrames) stable frame(s), \(objects.count) tracked object(s)"
        if let p50 = p50LoopMilliseconds {
            line += String(format: ", loop p50 %.1fms", p50)
        }
        return line
    }
}

/// Ask for an actual image of the screen.
///
/// The one read in the protocol whose content redaction cannot touch: pixels carry whatever was
/// on screen, secrets included. It exists for the rare situation nothing structured can describe,
/// and surfaces that expose it are expected to keep it off by default and say so when it is on.
public struct ScreenCaptureParams: Sendable, Hashable, Codable {
    public var target: CaptureTarget
    /// The longest edge of the returned image. Capped server-side.
    public var maximumLongestEdge: Int

    public init(target: CaptureTarget = .focusedWindow, maximumLongestEdge: Int = 1280) {
        self.target = target
        self.maximumLongestEdge = max(64, min(2048, maximumLongestEdge))
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            target: try container.decode(CaptureTarget.self, forKey: .target, default: .focusedWindow),
            maximumLongestEdge: try container.decode(Int.self, forKey: .maximumLongestEdge, default: 1280)
        )
    }
}

public struct ScreenCaptureResult: Sendable, Hashable, Codable {
    /// PNG, base64.
    public var pngBase64: String
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// What the pixels cover, in screen points.
    public var region: RobotRect

    public init(pngBase64: String, pixelWidth: Int, pixelHeight: Int, region: RobotRect) {
        self.pngBase64 = pngBase64
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.region = region
    }
}
