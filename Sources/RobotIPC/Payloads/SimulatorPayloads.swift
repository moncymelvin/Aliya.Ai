import Foundation
import RobotKit

public struct SimulatorDeviceParams: Sendable, Hashable, Codable {
    /// Omit for the booted device.
    public var device: String?
    /// How far back to read the log.
    public var lastSeconds: Int

    public init(device: String? = nil, lastSeconds: Int = 60) {
        self.device = device
        self.lastSeconds = max(1, min(3600, lastSeconds))
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            device: try container.decodeIfPresent(String.self, forKey: .device),
            lastSeconds: try container.decode(Int.self, forKey: .lastSeconds, default: 60)
        )
    }
}

public struct SimulatorListResult: Sendable, Hashable, Codable {
    public var devices: [SimulatorDevice]

    public init(devices: [SimulatorDevice] = []) { self.devices = devices }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        devices = try container.decode([SimulatorDevice].self, forKey: .devices, default: [])
    }
}

public struct SimulatorApplicationsResult: Sendable, Hashable, Codable {
    public var applications: [SimulatorApplication]

    public init(applications: [SimulatorApplication] = []) { self.applications = applications }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        applications = try container.decode([SimulatorApplication].self, forKey: .applications, default: [])
    }
}

/// Captured device log output. Redacted before it leaves the daemon, like every other capture.
public struct SimulatorLogResult: Sendable, Hashable, Codable {
    public var text: String

    public init(text: String = "") { self.text = text }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text, default: "")
    }
}
