import Foundation

/// One simulated device.
public struct SimulatorDevice: Sendable, Hashable, Codable {
    public var udid: String
    public var name: String
    /// `iOS 17.5`, `watchOS 10.5`.
    public var runtime: String
    /// `Booted`, `Shutdown`, `Booting`.
    public var state: String
    public var isAvailable: Bool

    public init(
        udid: String, name: String, runtime: String,
        state: String = "Shutdown", isAvailable: Bool = true
    ) {
        self.udid = udid
        self.name = name
        self.runtime = runtime
        self.state = state
        self.isAvailable = isAvailable
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            udid: try container.decode(String.self, forKey: .udid),
            name: try container.decode(String.self, forKey: .name, default: ""),
            runtime: try container.decode(String.self, forKey: .runtime, default: ""),
            state: try container.decode(String.self, forKey: .state, default: "Shutdown"),
            isAvailable: try container.decode(Bool.self, forKey: .isAvailable, default: true)
        )
    }

    public var isBooted: Bool { state == "Booted" }

    public var describedText: String {
        "\(name) (\(runtime))\(isBooted ? " — booted" : "")"
    }
}

/// An installed application in a simulator.
public struct SimulatorApplication: Sendable, Hashable, Codable {
    public var bundleIdentifier: String
    public var name: String
    public var path: String?

    public init(bundleIdentifier: String, name: String, path: String? = nil) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.path = path
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            bundleIdentifier: try container.decode(String.self, forKey: .bundleIdentifier),
            name: try container.decode(String.self, forKey: .name, default: ""),
            path: try container.decodeIfPresent(String.self, forKey: .path)
        )
    }
}

/// Something to do to a simulator.
///
/// One intent case with a small sub-vocabulary, rather than seven top-level cases: these all
/// belong to one subsystem, they all go to one adapter, and a caller reading the intent list
/// should see "simulator" once rather than a seventh of it seven times.
public enum SimulatorAction: Sendable, Hashable, Codable {
    case list
    /// Nil means the booted device, else the newest iPhone.
    case boot(device: String?)
    case shutdown(device: String?)
    case install(appPath: String, device: String?)
    case uninstall(bundleIdentifier: String, device: String?)
    case launch(bundleIdentifier: String, device: String?)
    case terminate(bundleIdentifier: String, device: String?)

    public var describedText: String {
        switch self {
        case .list: return "list devices"
        case .boot(let device): return "boot \(device ?? "a simulator")"
        case .shutdown(let device): return "shut down \(device ?? "the booted simulator")"
        case .install(let path, let device):
            return "install \((path as NSString).lastPathComponent) on \(device ?? "the booted simulator")"
        case .uninstall(let bundle, let device): return "uninstall \(bundle) from \(device ?? "the booted simulator")"
        case .launch(let bundle, let device): return "launch \(bundle) on \(device ?? "the booted simulator")"
        case .terminate(let bundle, let device): return "terminate \(bundle) on \(device ?? "the booted simulator")"
        }
    }

    public var describedTarget: String {
        switch self {
        case .list: return "the simulator list"
        case .boot(let d), .shutdown(let d): return d ?? "the booted simulator"
        case .install(_, let d), .uninstall(_, let d), .launch(_, let d), .terminate(_, let d):
            return d ?? "the booted simulator"
        }
    }

    /// Listing is free; booting takes a minute; the rest change what is installed or running.
    public var riskLevel: RiskLevel {
        switch self {
        case .list: return .low
        case .boot, .launch: return .low
        case .shutdown, .terminate: return .medium
        case .install: return .medium
        case .uninstall: return .high
        }
    }

    /// `{"action":"launch","bundleIdentifier":"…","device":"…"}`
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)
        switch self {
        case .list:
            try container.put("list", "action")
        case .boot(let device):
            try container.put("boot", "action")
            try container.putIfPresent(device, "device")
        case .shutdown(let device):
            try container.put("shutdown", "action")
            try container.putIfPresent(device, "device")
        case .install(let path, let device):
            try container.put("install", "action")
            try container.put(path, "appPath")
            try container.putIfPresent(device, "device")
        case .uninstall(let bundle, let device):
            try container.put("uninstall", "action")
            try container.put(bundle, "bundleIdentifier")
            try container.putIfPresent(device, "device")
        case .launch(let bundle, let device):
            try container.put("launch", "action")
            try container.put(bundle, "bundleIdentifier")
            try container.putIfPresent(device, "device")
        case .terminate(let bundle, let device):
            try container.put("terminate", "action")
            try container.put(bundle, "bundleIdentifier")
            try container.putIfPresent(device, "device")
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        let device = try container.optional(String.self, "device")
        switch try container.required(String.self, "action") {
        case "list": self = .list
        case "boot": self = .boot(device: device)
        case "shutdown": self = .shutdown(device: device)
        case "install":
            self = .install(appPath: try container.required(String.self, "appPath"), device: device)
        case "uninstall":
            self = .uninstall(bundleIdentifier: try container.required(String.self, "bundleIdentifier"), device: device)
        case "launch":
            self = .launch(bundleIdentifier: try container.required(String.self, "bundleIdentifier"), device: device)
        case "terminate":
            self = .terminate(bundleIdentifier: try container.required(String.self, "bundleIdentifier"), device: device)
        case let other:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath, debugDescription: "unknown simulator action \"\(other)\""
            ))
        }
    }
}
