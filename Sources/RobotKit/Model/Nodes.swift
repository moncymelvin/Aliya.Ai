import Foundation

// MARK: - Application

public struct ApplicationNode: Hashable, Sendable, Codable, Identifiable {
    public enum State: String, Hashable, Sendable, Codable {
        case running
        case hidden
        case notResponding
        case terminated
    }

    public var id: ApplicationID
    public var name: String
    public var bundleIdentifier: String?
    public var processIdentifier: Int32
    public var bundlePath: String?
    public var state: State
    public var isActive: Bool
    /// False for background/agent processes. The robot only builds UI trees for regular apps.
    public var isRegularApplication: Bool
    /// Whether this app exposes a usable accessibility tree. Some apps (notably Electron builds
    /// before the host enables it, and a few Java apps) run with AX disabled; knowing this early
    /// saves the action engine from wasting a tier on a dead end.
    public var supportsAccessibility: Bool
    public var windows: [WindowID]
    public var launchDate: Date?
    public var provenance: Provenance

    public init(
        id: ApplicationID,
        name: String,
        bundleIdentifier: String? = nil,
        processIdentifier: Int32,
        bundlePath: String? = nil,
        state: State = .running,
        isActive: Bool = false,
        isRegularApplication: Bool = true,
        supportsAccessibility: Bool = true,
        windows: [WindowID] = [],
        launchDate: Date? = nil,
        provenance: Provenance = Provenance(source: .workspace)
    ) {
        self.id = id
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.bundlePath = bundlePath
        self.state = state
        self.isActive = isActive
        self.isRegularApplication = isRegularApplication
        self.supportsAccessibility = supportsAccessibility
        self.windows = windows
        self.launchDate = launchDate
        self.provenance = provenance
    }
}

// MARK: - Window

public struct WindowNode: Hashable, Sendable, Codable, Identifiable {
    public var id: WindowID
    public var applicationID: ApplicationID
    public var title: String?
    public var subrole: String?
    public var frame: RobotRect?
    public var isFocused: Bool
    public var isMain: Bool
    public var isVisible: Bool
    public var isMinimized: Bool
    public var isFullScreen: Bool
    /// True for sheets, alerts and modal dialogs. The orchestrator treats the arrival of one of
    /// these as an interrupt: an unexpected modal is the single most common reason a plan derails.
    public var isModal: Bool
    /// Index in the app's window list at observation time. Part of the ID fallback.
    public var indexInApplication: Int
    /// Root element of this window's UI tree, if the tree has been read.
    public var rootElement: ElementID?
    public var provenance: Provenance

    public init(
        id: WindowID,
        applicationID: ApplicationID,
        title: String? = nil,
        subrole: String? = nil,
        frame: RobotRect? = nil,
        isFocused: Bool = false,
        isMain: Bool = false,
        isVisible: Bool = true,
        isMinimized: Bool = false,
        isFullScreen: Bool = false,
        isModal: Bool = false,
        indexInApplication: Int = 0,
        rootElement: ElementID? = nil,
        provenance: Provenance = Provenance(source: .accessibility)
    ) {
        self.id = id
        self.applicationID = applicationID
        self.title = title
        self.subrole = subrole
        self.frame = frame
        self.isFocused = isFocused
        self.isMain = isMain
        self.isVisible = isVisible
        self.isMinimized = isMinimized
        self.isFullScreen = isFullScreen
        self.isModal = isModal
        self.indexInApplication = indexInApplication
        self.rootElement = rootElement
        self.provenance = provenance
    }
}

// MARK: - Element value

/// The normalized value of a control.
///
/// AX hands back an untyped `CFTypeRef`; the DOM hands back strings; adapters hand back whatever
/// they like. Collapsing all of that into a small closed enum is what lets a `StateCondition`
/// like "this field equals 'foo'" be written once and evaluated against any source.
public enum ElementValue: Hashable, Sendable {
    case string(String)
    case number(Double)
    case boolean(Bool)

    public var stringValue: String {
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() ? String(Int(n)) : String(n)
        case .boolean(let b): return b ? "true" : "false"
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .number(let n): return n
        case .boolean(let b): return b ? 1 : 0
        case .string(let s): return Double(s)
        }
    }

    public var boolValue: Bool? {
        switch self {
        case .boolean(let b): return b
        case .number(let n): return n != 0
        case .string(let s):
            switch s.lowercased() {
            case "true", "yes", "1", "on": return true
            case "false", "no", "0", "off": return false
            default: return nil
            }
        }
    }
}

// MARK: - Element action

/// Something the element says it can do.
///
/// `kind` is the normalized intent; `name` is the source-specific action string the executor
/// will actually invoke (`AXPress`, `AXIncrement`, a DOM event name, an adapter command).
public struct ElementAction: Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case press
        case increment
        case decrement
        case confirm
        case cancel
        case showMenu
        case pick
        case raise
        case scrollToVisible
        case other
    }

    public var name: String
    public var kind: Kind
    public var localizedTitle: String?

    public init(name: String, kind: Kind, localizedTitle: String? = nil) {
        self.name = name
        self.kind = kind
        self.localizedTitle = localizedTitle
    }
}

// MARK: - UI element

public struct UIElementNode: Hashable, Sendable, Codable, Identifiable {
    public var id: ElementID
    /// Non-nil only when the application exposed a real, developer-assigned identifier
    /// (`AXIdentifier` / `accessibilityIdentifier`). When this is set, skills recorded against
    /// this element are durable across relaunches and even across most UI redesigns.
    public var stableID: String?
    public var role: ElementRole
    /// The untranslated role string from the source, kept for debugging and for adapters that
    /// need source-specific detail the normalized role discards.
    public var rawRole: String
    public var subrole: String?
    /// Best human-readable name: AXTitle, else AXDescription, else the title of a linked
    /// title-element, else nil.
    public var label: String?
    public var value: ElementValue?
    public var elementDescription: String?
    public var help: String?
    public var placeholder: String?
    public var frame: RobotRect?
    public var isEnabled: Bool
    public var isFocused: Bool
    public var isVisible: Bool
    public var isSelected: Bool?
    public var actions: [ElementAction]
    public var parent: ElementID?
    public var children: [ElementID]
    public var applicationID: ApplicationID
    public var windowID: WindowID?
    /// Depth below the window root. Used as a weak tie-break: shallower is usually more salient.
    public var depth: Int
    public var indexInParent: Int
    /// Structural route from the window root, for re-resolving this element after the underlying
    /// handle goes stale.
    public var path: ElementPath
    public var metadata: [String: String]
    public var provenance: Provenance

    public init(
        id: ElementID,
        stableID: String? = nil,
        role: ElementRole,
        rawRole: String,
        subrole: String? = nil,
        label: String? = nil,
        value: ElementValue? = nil,
        elementDescription: String? = nil,
        help: String? = nil,
        placeholder: String? = nil,
        frame: RobotRect? = nil,
        isEnabled: Bool = true,
        isFocused: Bool = false,
        isVisible: Bool = true,
        isSelected: Bool? = nil,
        actions: [ElementAction] = [],
        parent: ElementID? = nil,
        children: [ElementID] = [],
        applicationID: ApplicationID,
        windowID: WindowID? = nil,
        depth: Int = 0,
        indexInParent: Int = 0,
        path: ElementPath = ElementPath(),
        metadata: [String: String] = [:],
        provenance: Provenance = Provenance(source: .accessibility)
    ) {
        self.id = id
        self.stableID = stableID
        self.role = role
        self.rawRole = rawRole
        self.subrole = subrole
        self.label = label
        self.value = value
        self.elementDescription = elementDescription
        self.help = help
        self.placeholder = placeholder
        self.frame = frame
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.isVisible = isVisible
        self.isSelected = isSelected
        self.actions = actions
        self.parent = parent
        self.children = children
        self.applicationID = applicationID
        self.windowID = windowID
        self.depth = depth
        self.indexInParent = indexInParent
        self.path = path
        self.metadata = metadata
        self.provenance = provenance
    }

    /// Every string on this element a human might have meant when naming it.
    ///
    /// Order matters: the finder scores against these in sequence and the earlier entries carry
    /// more weight, because a title is a stronger claim to identity than a tooltip.
    public var searchableStrings: [(text: String, weight: Double, field: String)] {
        var out: [(String, Double, String)] = []
        if let label, !label.isEmpty { out.append((label, 1.00, "label")) }
        if let elementDescription, !elementDescription.isEmpty, elementDescription != label {
            out.append((elementDescription, 0.95, "description"))
        }
        if let stableID, !stableID.isEmpty { out.append((stableID, 0.90, "identifier")) }
        if case .string(let s) = value, !s.isEmpty { out.append((s, 0.85, "value")) }
        if let placeholder, !placeholder.isEmpty { out.append((placeholder, 0.80, "placeholder")) }
        if let help, !help.isEmpty { out.append((help, 0.70, "help")) }
        return out.map { (text: $0.0, weight: $0.1, field: $0.2) }
    }

    public func canPerform(_ kind: ElementAction.Kind) -> Bool {
        actions.contains { $0.kind == kind }
    }

    public var isInteractable: Bool {
        isEnabled && isVisible && (!actions.isEmpty || role.isTextInput)
    }

    /// A one-line rendering for logs and for LLM context. Compactness matters here: this is the
    /// representation the reasoning gateway ships, and token budget is a real constraint.
    public var compactDescription: String {
        var parts = ["\(role)"]
        if let label, !label.isEmpty { parts.append("\"\(label)\"") }
        if let stableID { parts.append("#\(stableID)") }
        if case .string(let s) = value, !s.isEmpty, s.count < 60 { parts.append("=\"\(s)\"") }
        if !isEnabled { parts.append("(disabled)") }
        if isFocused { parts.append("(focused)") }
        return parts.joined(separator: " ")
    }
}

// MARK: - ElementValue wire form

extension ElementValue: Codable {

    /// The value itself: `"Ada"`, `42`, `true`.
    ///
    /// A control's value is a value; wrapping it in `{"string":{"_0":"Ada"}}` tells a reader
    /// nothing the JSON type does not already say.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .boolean(let value): try container.encode(value)
        }
    }

    public init(from decoder: any Decoder) throws {
        if let container = try? decoder.singleValueContainer() {
            // Bool before the numeric cases, so JSON `true` does not arrive as a number.
            if let value = try? container.decode(Bool.self) { self = .boolean(value); return }
            if let value = try? container.decode(Double.self) { self = .number(value); return }
            if let value = try? container.decode(String.self) { self = .string(value); return }
        }

        let (name, container, key) = try WireCoding.legacyCase(decoder)
        switch name {
        case "string": self = .string(try WireCoding.legacyPayload(String.self, from: container, key: key))
        case "number": self = .number(try WireCoding.legacyPayload(Double.self, from: container, key: key))
        case "boolean": self = .boolean(try WireCoding.legacyPayload(Bool.self, from: container, key: key))
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown element value \"\(name)\""
            ))
        }
    }
}
