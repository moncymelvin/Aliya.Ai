import Foundation

/// One entry in an application's menu, as the robot found it.
public struct MenuItemDescriptor: Sendable, Hashable, Codable {
    /// The title as the application spells it, decorations and all: "Export…", "Save As…".
    public var title: String
    /// Position among its siblings, so a caller can refer to it again unambiguously.
    public var index: Int
    public var isEnabled: Bool
    /// Whether this opens a further menu rather than doing something.
    public var hasSubmenu: Bool
    /// The keyboard equivalent, if the application advertises one: "⌘S", "⇧⌘E".
    ///
    /// Worth carrying even when the robot presses the item directly: it is the most reliable
    /// description of a menu item for a person reading a log, and a faster route for a caller
    /// that would rather send a key chord.
    public var keyboardShortcut: String?
    /// A tick, a dash, or nothing — the state of a checkable item.
    public var markCharacter: String?
    public var role: ElementRole

    public init(
        title: String,
        index: Int,
        isEnabled: Bool = true,
        hasSubmenu: Bool = false,
        keyboardShortcut: String? = nil,
        markCharacter: String? = nil,
        role: ElementRole = .menuItem
    ) {
        self.title = title
        self.index = index
        self.isEnabled = isEnabled
        self.hasSubmenu = hasSubmenu
        self.keyboardShortcut = keyboardShortcut
        self.markCharacter = markCharacter
        self.role = role
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            title: try container.decode(String.self, forKey: .title),
            index: try container.decode(Int.self, forKey: .index, default: 0),
            isEnabled: try container.decode(Bool.self, forKey: .isEnabled, default: true),
            hasSubmenu: try container.decode(Bool.self, forKey: .hasSubmenu, default: false),
            keyboardShortcut: try container.decodeIfPresent(String.self, forKey: .keyboardShortcut),
            markCharacter: try container.decodeIfPresent(String.self, forKey: .markCharacter),
            role: try container.decode(ElementRole.self, forKey: .role, default: .menuItem)
        )
    }

    /// A one-line rendering for a log or a prompt.
    public var describedText: String {
        var line = title
        if let keyboardShortcut { line += " (\(keyboardShortcut))" }
        if hasSubmenu { line += " ▸" }
        if !isEnabled { line += " [disabled]" }
        if let markCharacter, !markCharacter.isEmpty { line += " [\(markCharacter)]" }
        return line
    }
}

/// A menu path that resolved, component by component.
///
/// Returned rather than a bare success, because *which* item a fuzzy match chose is the thing a
/// caller most needs to see. "File → Export…" resolving to "File → Export All…" is a different
/// action from the one that was asked for, and it should be visible in the result, in the log and
/// in the approval prompt rather than discovered afterwards.
public struct MenuResolution: Sendable, Hashable, Codable {
    public var application: String
    public var requestedPath: [String]
    /// One descriptor per requested component, in order.
    public var resolved: [MenuItemDescriptor]
    /// How well each component matched, 0...1.
    public var scores: [Double]
    /// Whether menus had to be opened on screen to read them.
    ///
    /// Most applications publish their whole menu structure through accessibility without
    /// opening anything, which is invisible to the user. Some populate a menu only when it is
    /// about to be shown, and those have to be opened. A caller that cares whether the screen
    /// flickered can tell the difference.
    public var requiredOpening: Bool

    public init(
        application: String,
        requestedPath: [String],
        resolved: [MenuItemDescriptor] = [],
        scores: [Double] = [],
        requiredOpening: Bool = false
    ) {
        self.application = application
        self.requestedPath = requestedPath
        self.resolved = resolved
        self.scores = scores
        self.requiredOpening = requiredOpening
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            application: try container.decode(String.self, forKey: .application),
            requestedPath: try container.decode([String].self, forKey: .requestedPath, default: []),
            resolved: try container.decode([MenuItemDescriptor].self, forKey: .resolved, default: []),
            scores: try container.decode([Double].self, forKey: .scores, default: []),
            requiredOpening: try container.decode(Bool.self, forKey: .requiredOpening, default: false)
        )
    }

    /// `File → Export…`
    public var describedText: String {
        resolved.map(\.title).joined(separator: " → ")
    }

    /// The weakest link. A path is only as well resolved as its least certain component.
    public var confidence: Double { scores.min() ?? 0 }

    /// The item the action would act on.
    public var target: MenuItemDescriptor? { resolved.last }
}
