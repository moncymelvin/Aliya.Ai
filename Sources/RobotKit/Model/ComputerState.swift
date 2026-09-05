import Foundation

/// The robot's normalized model of the computer at a point in time.
///
/// This is an immutable value. `StateGraph` owns the mutable one and hands out snapshots; every
/// consumer — finder, action engine, conditions, reasoning gateway — reads a snapshot, so nothing
/// can observe a half-applied update.
public struct ComputerState: Sendable, Codable {
    public var timestamp: Date
    /// Monotonically increasing; lets callers tell "nothing changed" from "I re-read the world".
    public var generation: UInt64

    public var applications: [ApplicationID: ApplicationNode]
    public var windows: [WindowID: WindowNode]
    public var elements: [ElementID: UIElementNode]

    public var frontmostApplication: ApplicationID?
    public var focusedWindow: WindowID?
    public var focusedElement: ElementID?

    public init(
        timestamp: Date = Date(),
        generation: UInt64 = 0,
        applications: [ApplicationID: ApplicationNode] = [:],
        windows: [WindowID: WindowNode] = [:],
        elements: [ElementID: UIElementNode] = [:],
        frontmostApplication: ApplicationID? = nil,
        focusedWindow: WindowID? = nil,
        focusedElement: ElementID? = nil
    ) {
        self.timestamp = timestamp
        self.generation = generation
        self.applications = applications
        self.windows = windows
        self.elements = elements
        self.frontmostApplication = frontmostApplication
        self.focusedWindow = focusedWindow
        self.focusedElement = focusedElement
    }

    // MARK: Lookup

    public func application(_ id: ApplicationID) -> ApplicationNode? { applications[id] }
    public func window(_ id: WindowID) -> WindowNode? { windows[id] }
    public func element(_ id: ElementID) -> UIElementNode? { elements[id] }

    public var frontmostApplicationNode: ApplicationNode? {
        frontmostApplication.flatMap { applications[$0] }
    }

    public var focusedWindowNode: WindowNode? {
        focusedWindow.flatMap { windows[$0] }
    }

    /// Locate an application by bundle id, exact name, or case-insensitive name.
    ///
    /// Name matching is last because two apps can share a display name; bundle ids cannot.
    public func findApplication(matching selector: ApplicationSelector) -> ApplicationNode? {
        switch selector {
        case .bundleIdentifier(let bundle):
            return applications.values.first { $0.bundleIdentifier == bundle }
        case .name(let name):
            if let exact = applications.values.first(where: { $0.name == name }) { return exact }
            let lowered = name.lowercased()
            return applications.values.first { $0.name.lowercased() == lowered }
                ?? applications.values.first { $0.name.lowercased().contains(lowered) }
        case .processIdentifier(let pid):
            return applications.values.first { $0.processIdentifier == pid }
        case .frontmost:
            return frontmostApplicationNode
        case .path(let path):
            return applications.values.first { $0.bundlePath == path }
        }
    }

    public func windows(of application: ApplicationID) -> [WindowNode] {
        windows.values
            .filter { $0.applicationID == application }
            .sorted { $0.indexInApplication < $1.indexInApplication }
    }

    public func elements(in window: WindowID) -> [UIElementNode] {
        elements.values.filter { $0.windowID == window }
    }

    public func elements(of application: ApplicationID) -> [UIElementNode] {
        elements.values.filter { $0.applicationID == application }
    }

    public func children(of element: ElementID) -> [UIElementNode] {
        guard let node = elements[element] else { return [] }
        return node.children.compactMap { elements[$0] }
    }

    /// Walk up to the window root. Bounded, because a malformed tree with a parent cycle would
    /// otherwise hang the finder — and malformed AX trees are a real thing in the wild.
    public func ancestors(of element: ElementID, limit: Int = 64) -> [UIElementNode] {
        var out: [UIElementNode] = []
        var seen: Set<ElementID> = [element]
        var cursor = elements[element]?.parent
        while let id = cursor, out.count < limit, !seen.contains(id) {
            seen.insert(id)
            guard let node = elements[id] else { break }
            out.append(node)
            cursor = node.parent
        }
        return out
    }

    public func descendants(of element: ElementID, limit: Int = 5000) -> [UIElementNode] {
        var out: [UIElementNode] = []
        var stack: [ElementID] = elements[element]?.children ?? []
        var seen: Set<ElementID> = [element]
        while let id = stack.popLast(), out.count < limit {
            guard !seen.contains(id), let node = elements[id] else { continue }
            seen.insert(id)
            out.append(node)
            stack.append(contentsOf: node.children)
        }
        return out
    }

    /// True when any visible window is a sheet, alert or modal dialog.
    ///
    /// The orchestrator checks this before every step. An unexpected modal is the number-one
    /// cause of a plan quietly doing the wrong thing, so it is worth a first-class query.
    public var hasModalWindow: Bool {
        windows.values.contains { $0.isModal && $0.isVisible }
    }

    public var modalWindows: [WindowNode] {
        windows.values.filter { $0.isModal && $0.isVisible }
    }

    // MARK: Summary

    /// A compact, human- and LLM-readable summary.
    ///
    /// This is what the reasoning gateway sends instead of a screenshot or a full tree. Keeping
    /// it small is a hard requirement, not a nicety.
    public func summary(maxElementsPerWindow: Int = 25) -> String {
        var lines: [String] = []
        lines.append("Frontmost: \(frontmostApplicationNode?.name ?? "unknown")")
        for app in applications.values.sorted(by: { $0.name < $1.name }) where app.isRegularApplication {
            let appWindows = windows(of: app.id)
            guard app.isActive || !appWindows.isEmpty else { continue }
            lines.append("App \(app.name) [\(app.bundleIdentifier ?? "pid:\(app.processIdentifier)")] \(app.state.rawValue)\(app.isActive ? " ACTIVE" : "")")
            for win in appWindows {
                var flags: [String] = []
                if win.isFocused { flags.append("focused") }
                if win.isModal { flags.append("MODAL") }
                if win.isMinimized { flags.append("minimized") }
                let flagText = flags.isEmpty ? "" : " (\(flags.joined(separator: ",")))"
                lines.append("  Window \"\(win.title ?? "untitled")\"\(flagText)")
                let interactables = elements(in: win.id)
                    .filter { $0.isInteractable && !$0.role.isContainer }
                    .sorted { ($0.frame?.minY ?? 0, $0.frame?.minX ?? 0) < ($1.frame?.minY ?? 0, $1.frame?.minX ?? 0) }
                for element in interactables.prefix(maxElementsPerWindow) {
                    lines.append("    - \(element.compactDescription)")
                }
                if interactables.count > maxElementsPerWindow {
                    lines.append("    ... \(interactables.count - maxElementsPerWindow) more interactive elements")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    public var counts: (applications: Int, windows: Int, elements: Int) {
        (applications.count, windows.count, elements.count)
    }
}

/// How a caller names an application without knowing its internals.
public enum ApplicationSelector: Hashable, Sendable, CustomStringConvertible {
    case bundleIdentifier(String)
    case name(String)
    case processIdentifier(Int32)
    case path(String)
    case frontmost

    public var description: String {
        switch self {
        case .bundleIdentifier(let b): return "bundle:\(b)"
        case .name(let n): return "name:\(n)"
        case .processIdentifier(let p): return "pid:\(p)"
        case .path(let p): return "path:\(p)"
        case .frontmost: return "frontmost"
        }
    }

    /// Interpret a user-typed string. A string containing a dot and no space is almost
    /// certainly a bundle id ("com.apple.Safari"); anything else is a display name.
    public static func parse(_ text: String) -> ApplicationSelector {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") || trimmed.hasSuffix(".app") { return .path(trimmed) }
        if trimmed.contains("."), !trimmed.contains(" "), trimmed.split(separator: ".").count >= 2 {
            return .bundleIdentifier(trimmed)
        }
        if let pid = Int32(trimmed) { return .processIdentifier(pid) }
        return .name(trimmed)
    }
}

// MARK: - ApplicationSelector wire form

extension ApplicationSelector: Codable {

    /// `"frontmost"`, or a single-key object: `{"bundleIdentifier": "com.apple.Safari"}`.
    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .frontmost:
            var container = encoder.singleValueContainer()
            try container.encode("frontmost")
        case .bundleIdentifier(let value):
            var container = encoder.container(keyedBy: AnyCodingKey.self)
            try container.encode(value, forKey: AnyCodingKey(stringValue: "bundleIdentifier"))
        case .name(let value):
            var container = encoder.container(keyedBy: AnyCodingKey.self)
            try container.encode(value, forKey: AnyCodingKey(stringValue: "name"))
        case .path(let value):
            var container = encoder.container(keyedBy: AnyCodingKey.self)
            try container.encode(value, forKey: AnyCodingKey(stringValue: "path"))
        case .processIdentifier(let value):
            var container = encoder.container(keyedBy: AnyCodingKey.self)
            try container.encode(value, forKey: AnyCodingKey(stringValue: "processIdentifier"))
        }
    }

    public init(from decoder: any Decoder) throws {
        if let container = try? decoder.singleValueContainer(),
           let name = try? container.decode(String.self) {
            guard name == "frontmost" else {
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "unknown application selector \"\(name)\""
                ))
            }
            self = .frontmost
            return
        }

        let (name, container, key) = try WireCoding.legacyCase(decoder)
        func string() throws -> String {
            if let direct = try? container.decode(String.self, forKey: key) { return direct }
            return try WireCoding.legacyPayload(String.self, from: container, key: key)
        }

        switch name {
        case "bundleIdentifier": self = .bundleIdentifier(try string())
        case "name": self = .name(try string())
        case "path": self = .path(try string())
        case "processIdentifier":
            if let direct = try? container.decode(Int32.self, forKey: key) {
                self = .processIdentifier(direct)
            } else {
                self = .processIdentifier(try WireCoding.legacyPayload(Int32.self, from: container, key: key))
            }
        case "frontmost": self = .frontmost
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown application selector \"\(name)\""
            ))
        }
    }
}
