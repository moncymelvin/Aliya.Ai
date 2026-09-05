import Foundation
import RobotKit

/// The wire form of `RobotControl.Mode`.
///
/// Mirrored rather than reused so that the protocol's vocabulary is fixed by this module. If the
/// engine ever renames a case, the wire contract does not silently change underneath connected
/// clients — the mapping fails to compile instead.
public enum ControlModeWire: String, Sendable, Hashable, Codable, CaseIterable {
    case running
    case paused
    case stopped
}

public struct ControlStatusResult: Sendable, Hashable, Codable {
    public var mode: ControlModeWire
    /// Why the robot was stopped, when it was.
    public var reason: String?
    /// True when the robot is executing something right now.
    public var isBusy: Bool
    public var activeTaskCount: Int

    public init(mode: ControlModeWire, reason: String? = nil, isBusy: Bool = false, activeTaskCount: Int = 0) {
        self.mode = mode
        self.reason = reason
        self.isBusy = isBusy
        self.activeTaskCount = activeTaskCount
    }
}

public struct ControlStopParams: Sendable, Hashable, Codable {
    public var reason: String

    public init(reason: String = "stopped by a client") {
        self.reason = reason
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        reason = try container.decode(String.self, forKey: .reason, default: "stopped by a client")
    }
}
