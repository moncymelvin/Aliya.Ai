import Foundation

/// The robot's normalized vocabulary for what a UI element *is*.
///
/// Deliberately not `AXRole`. The whole point of the state graph is that a button coming from the
/// accessibility tree, a `<button>` coming from a DOM bridge, and a tappable control reported by a
/// simulator adapter all arrive as `.button`, so the finder and the action engine never need to
/// know which perception source produced them.
///
/// `.other` keeps unknown roles addressable instead of throwing information away.
public enum ElementRole: Hashable, Sendable, CustomStringConvertible {
    case application
    case window
    case sheet
    case dialog
    case drawer
    case popover
    case button
    case popUpButton
    case menuButton
    case checkBox
    case radioButton
    case radioGroup
    case disclosureTriangle
    case slider
    case stepper
    case textField
    case secureTextField
    case textArea
    case staticText
    case link
    case image
    case menu
    case menuItem
    case menuBar
    case menuBarItem
    case list
    case table
    case outline
    case row
    case column
    case cell
    case tabGroup
    case tab
    case toolbar
    case group
    case splitGroup
    case splitter
    case scrollArea
    case scrollBar
    case progressIndicator
    case busyIndicator
    case comboBox
    case webArea
    case heading
    case toolbarButton
    case unknown
    case other(String)

    /// Every case spelled out.
    ///
    /// Emphatically *not* `String(describing: self)`: this type conforms to
    /// `CustomStringConvertible`, so `String(describing:)` calls straight back into this
    /// property. That is unbounded recursion, and it presents as a stack-overflow crash the
    /// moment any element is logged rather than as a compile error.
    ///
    /// Writing the cases out also makes the strings a stable contract — they appear in logs,
    /// in skill definitions and in reasoning payloads, so they must not shift because a case
    /// was renamed.
    public var description: String {
        switch self {
        case .application: return "application"
        case .window: return "window"
        case .sheet: return "sheet"
        case .dialog: return "dialog"
        case .drawer: return "drawer"
        case .popover: return "popover"
        case .button: return "button"
        case .popUpButton: return "popUpButton"
        case .menuButton: return "menuButton"
        case .checkBox: return "checkBox"
        case .radioButton: return "radioButton"
        case .radioGroup: return "radioGroup"
        case .disclosureTriangle: return "disclosureTriangle"
        case .slider: return "slider"
        case .stepper: return "stepper"
        case .textField: return "textField"
        case .secureTextField: return "secureTextField"
        case .textArea: return "textArea"
        case .staticText: return "staticText"
        case .link: return "link"
        case .image: return "image"
        case .menu: return "menu"
        case .menuItem: return "menuItem"
        case .menuBar: return "menuBar"
        case .menuBarItem: return "menuBarItem"
        case .list: return "list"
        case .table: return "table"
        case .outline: return "outline"
        case .row: return "row"
        case .column: return "column"
        case .cell: return "cell"
        case .tabGroup: return "tabGroup"
        case .tab: return "tab"
        case .toolbar: return "toolbar"
        case .group: return "group"
        case .splitGroup: return "splitGroup"
        case .splitter: return "splitter"
        case .scrollArea: return "scrollArea"
        case .scrollBar: return "scrollBar"
        case .progressIndicator: return "progressIndicator"
        case .busyIndicator: return "busyIndicator"
        case .comboBox: return "comboBox"
        case .webArea: return "webArea"
        case .heading: return "heading"
        case .toolbarButton: return "toolbarButton"
        case .unknown: return "unknown"
        case .other(let raw): return raw
        }
    }

    /// Roles a user would normally think of as "a thing you press".
    ///
    /// Used by the semantic finder to break ties: when a query says "continue" and both a label
    /// and a button match, the button wins, because a person asking to press "continue" means
    /// the control, not the text next to it.
    public var isActivatable: Bool {
        switch self {
        case .button, .popUpButton, .menuButton, .checkBox, .radioButton, .link,
             .menuItem, .menuBarItem, .tab, .toolbarButton, .disclosureTriangle:
            return true
        default:
            return false
        }
    }

    /// Roles worth asking an element for its action list.
    ///
    /// Copying action names is a separate IPC round trip per element — it cannot be batched with
    /// the attribute read — and on a document-heavy window it costs as much as every other
    /// attribute combined. Structural and static roles essentially never carry an action worth
    /// acting on, so the perception layer skips them; the action layer still probes the one
    /// element it is about to act on, so nothing becomes unreachable.
    public var mayExposeActions: Bool {
        switch self {
        case .staticText, .group, .splitGroup, .splitter, .scrollArea, .scrollBar,
             .image, .heading, .progressIndicator, .busyIndicator, .menuBar, .toolbar,
             .webArea, .application, .window, .column, .unknown:
            return false
        default:
            return true
        }
    }

    /// Roles that accept typed text.
    public var isTextInput: Bool {
        switch self {
        case .textField, .secureTextField, .textArea, .comboBox:
            return true
        default:
            return false
        }
    }

    /// Roles that are structural containers rather than interactive controls. The finder
    /// penalizes these, because matching "settings" to a giant enclosing group is almost never
    /// what the caller wanted.
    public var isContainer: Bool {
        switch self {
        case .group, .splitGroup, .scrollArea, .window, .sheet, .drawer, .popover,
             .list, .table, .outline, .tabGroup, .toolbar, .application, .row, .column:
            return true
        default:
            return false
        }
    }

    /// Words a natural-language query might use for this role.
    ///
    /// This is what makes `find("continue button")` work without an LLM: the query parser
    /// strips a trailing role word and turns it into a role hint.
    public var synonyms: [String] {
        switch self {
        case .button: return ["button", "btn"]
        case .toolbarButton: return ["button", "toolbar button"]
        case .popUpButton: return ["dropdown", "popup", "popup button", "select", "menu"]
        case .menuButton: return ["menu button", "dropdown"]
        case .checkBox: return ["checkbox", "check box", "toggle", "switch"]
        case .radioButton: return ["radio", "radio button", "option"]
        case .textField: return ["field", "text field", "textfield", "input", "textbox", "text box"]
        case .secureTextField: return ["password", "password field", "secure field"]
        case .textArea: return ["text area", "textarea", "editor", "text view"]
        case .staticText: return ["text", "label", "static text"]
        case .link: return ["link", "hyperlink"]
        case .image: return ["image", "icon", "picture"]
        case .menu: return ["menu"]
        case .menuItem: return ["menu item", "menuitem"]
        case .menuBar: return ["menu bar", "menubar"]
        case .menuBarItem: return ["menu bar item", "menubar item"]
        case .list: return ["list"]
        case .table: return ["table", "grid"]
        case .outline: return ["outline", "tree", "sidebar"]
        case .row: return ["row"]
        case .cell: return ["cell"]
        case .tab: return ["tab"]
        case .tabGroup: return ["tabs", "tab group", "tab bar"]
        case .toolbar: return ["toolbar"]
        case .window: return ["window"]
        case .sheet: return ["sheet", "dialog", "modal"]
        case .dialog: return ["dialog", "alert", "modal"]
        case .popover: return ["popover"]
        case .slider: return ["slider"]
        case .stepper: return ["stepper"]
        case .comboBox: return ["combo box", "combobox", "dropdown", "autocomplete"]
        case .progressIndicator: return ["progress", "progress bar", "spinner"]
        case .busyIndicator: return ["spinner", "loading"]
        case .disclosureTriangle: return ["disclosure", "triangle", "expander", "chevron"]
        case .scrollArea: return ["scroll area", "scroll view"]
        case .heading: return ["heading", "title", "header"]
        case .group: return ["group", "container", "section"]
        default: return []
        }
    }

    /// All roles that a given query word could be asking for.
    public static func roles(matchingSynonym word: String) -> [ElementRole] {
        let needle = word.lowercased().trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return [] }
        return allConcreteCases.filter { $0.synonyms.contains(needle) }
    }

    /// Every case except `.other`, for synonym scanning.
    public static let allConcreteCases: [ElementRole] = [
        .application, .window, .sheet, .dialog, .drawer, .popover, .button, .popUpButton,
        .menuButton, .checkBox, .radioButton, .radioGroup, .disclosureTriangle, .slider, .stepper,
        .textField, .secureTextField, .textArea, .staticText, .link, .image, .menu, .menuItem,
        .menuBar, .menuBarItem, .list, .table, .outline, .row, .column, .cell, .tabGroup, .tab,
        .toolbar, .group, .splitGroup, .splitter, .scrollArea, .scrollBar, .progressIndicator,
        .busyIndicator, .comboBox, .webArea, .heading, .toolbarButton, .unknown,
    ]
}

// MARK: - Codable

extension ElementRole: Codable {

    /// Encoded as a plain string: `"button"`, `"textField"`, or the raw role for `.other`.
    ///
    /// Swift's synthesized conformance would write `{"button":{}}`, and `.other("AXCustom")` as
    /// `{"other":{"_0":"AXCustom"}}` — where `_0` is a compiler-generated label for an unnamed
    /// associated value. That is a Swift implementation detail leaking into a wire contract that
    /// clients in other languages have to write by hand. A role is a name; it should look like
    /// one on the wire.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    public init(from decoder: any Decoder) throws {
        if let container = try? decoder.singleValueContainer(),
           let name = try? container.decode(String.self) {
            self = ElementRole.named(name)
            return
        }
        // Fall back to the synthesized shape so skills persisted before this change keep
        // loading. Reading an old format costs a few lines; making a user's stored workflows
        // undecodable costs them the workflows.
        self = try ElementRole(legacyFrom: decoder)
    }

    private init(legacyFrom decoder: any Decoder) throws {
        struct AnyKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        let container = try decoder.container(keyedBy: AnyKey.self)
        guard let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "expected a role name or a legacy single-key object"
            ))
        }

        if key.stringValue == "other" {
            let nested = try container.nestedContainer(keyedBy: AnyKey.self, forKey: key)
            let raw = try nested.decode(String.self, forKey: AnyKey(stringValue: "_0"))
            self = .other(raw)
        } else {
            self = ElementRole.named(key.stringValue)
        }
    }

    /// Resolve a role name. Unrecognised names become `.other`, so a role this build has never
    /// heard of survives a round trip instead of collapsing to `.unknown`.
    public static func named(_ name: String) -> ElementRole {
        namesToRoles[name] ?? .other(name)
    }

    private static let namesToRoles: [String: ElementRole] = Dictionary(
        uniqueKeysWithValues: allConcreteCases.map { ($0.description, $0) }
    )
}
