import Foundation

/// Identity of a running application. Prefers the bundle identifier because it survives
/// relaunches; falls back to the pid for processes without a bundle (many CLI-launched apps).
public struct ApplicationID: Hashable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public init(bundleIdentifier: String) { self.rawValue = bundleIdentifier }
    public init(processIdentifier: Int32) { self.rawValue = "pid:\(processIdentifier)" }

    public var description: String { rawValue }
}

/// Identity of a window.
///
/// macOS gives us no durable window handle through the Accessibility API, so this is derived:
/// `<applicationID>/win:<discriminator>` where the discriminator is the AX window number when the
/// app exposes one, and otherwise a hash of (title, index-in-window-list).
public struct WindowID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public init(application: ApplicationID, discriminator: String) {
        self.rawValue = "\(application.rawValue)/win:\(discriminator)"
    }

    public var description: String { rawValue }
}

/// Identity of a UI element.
///
/// There is no such thing as a durable element handle on macOS. `AXUIElement` references go stale
/// the moment a view is recycled, and comparing them is unreliable across observations. So the
/// robot mints its own identity from whatever is most stable, in this order:
///
///   1. `AXIdentifier` — set deliberately by the app developer. Genuinely stable. Rare but gold.
///   2. A structural path — role + sibling index from the window root, hashed.
///
/// `UIElementNode.stableID` records whether case 1 applied, so callers (and skills) can tell the
/// difference between "this ID will survive a relaunch" and "this ID is good for this snapshot".
public struct ElementID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public var description: String { rawValue }
}

/// A structural route from a window root to an element: the sibling index at each level.
///
/// This is the robot's answer to element handle staleness. When a stored `ElementID` no longer
/// resolves, the path is replayed from the window root and the role at each step is verified.
/// It is not infallible — a list that reorders will defeat it — but it is far more durable than
/// a raw pointer and it is cheap to store in a skill.
public struct ElementPath: Hashable, Sendable, Codable, CustomStringConvertible {
    public struct Step: Hashable, Sendable, Codable {
        public var role: String
        public var index: Int

        public init(role: String, index: Int) {
            self.role = role
            self.index = index
        }
    }

    public var steps: [Step]

    public init(steps: [Step] = []) { self.steps = steps }

    public func appending(role: String, index: Int) -> ElementPath {
        ElementPath(steps: steps + [Step(role: role, index: index)])
    }

    public var depth: Int { steps.count }

    public var description: String {
        steps.map { "\($0.role)[\($0.index)]" }.joined(separator: "/")
    }
}

// MARK: - Identifier wire forms

/// Identifiers are plain strings on the wire.
///
/// Each of these is a one-field wrapper, and Swift's synthesized conformance would write
/// `{"rawValue":"com.apple.Safari"}` — an object whose only purpose is to restate the type. They
/// appear on every node in the state graph and in nearly every request, so the difference is both
/// a readability and a size one.
extension ApplicationID: Codable {
    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try RawIdentifierCoding.decode(decoder))
    }

    public func encode(to encoder: any Encoder) throws {
        try RawIdentifierCoding.encode(rawValue, to: encoder)
    }
}

extension WindowID: Codable {
    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try RawIdentifierCoding.decode(decoder))
    }

    public func encode(to encoder: any Encoder) throws {
        try RawIdentifierCoding.encode(rawValue, to: encoder)
    }
}

extension ElementID: Codable {
    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try RawIdentifierCoding.decode(decoder))
    }

    public func encode(to encoder: any Encoder) throws {
        try RawIdentifierCoding.encode(rawValue, to: encoder)
    }
}

enum RawIdentifierCoding {
    static func encode(_ rawValue: String, to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static func decode(_ decoder: any Decoder) throws -> String {
        if let container = try? decoder.singleValueContainer(),
           let value = try? container.decode(String.self) {
            return value
        }
        // The synthesized `{"rawValue": …}` shape, so anything persisted earlier still loads.
        let container = try decoder.container(keyedBy: AnyCodingKey.self)
        return try container.decode(String.self, forKey: AnyCodingKey(stringValue: "rawValue"))
    }
}

// MARK: - Dictionary keys

/// Identifiers are usable as JSON object keys.
///
/// Without this, `[ApplicationID: ApplicationNode]` encodes as a flat array of alternating keys
/// and values — `["com.apple.Safari", {…}, "com.apple.Finder", {…}]` — because Swift only emits
/// a JSON object when the key type is `String`, `Int`, or `CodingKeyRepresentable`. The state
/// graph is three such dictionaries, so this is the difference between
/// `state.applications["com.apple.Safari"]` and walking an array two elements at a time.
extension ApplicationID: CodingKeyRepresentable {
    public var codingKey: any CodingKey { AnyCodingKey(stringValue: rawValue) }

    public init?<T: CodingKey>(codingKey: T) {
        self.init(rawValue: codingKey.stringValue)
    }
}

extension WindowID: CodingKeyRepresentable {
    public var codingKey: any CodingKey { AnyCodingKey(stringValue: rawValue) }

    public init?<T: CodingKey>(codingKey: T) {
        self.init(rawValue: codingKey.stringValue)
    }
}

extension ElementID: CodingKeyRepresentable {
    public var codingKey: any CodingKey { AnyCodingKey(stringValue: rawValue) }

    public init?<T: CodingKey>(codingKey: T) {
        self.init(rawValue: codingKey.stringValue)
    }
}
