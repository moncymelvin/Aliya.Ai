import Foundation

// MARK: - StateChange wire form

extension StateChange: Codable {

    /// `{"change":"windowOpened","window":"…","title":"…"}`.
    ///
    /// Every state change a client sees arrives inside a `StateEvent`, so this is the shape a
    /// browser or editor bridge reads most often of all.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: AnyCodingKey.self)

        func application(_ name: String, _ id: ApplicationID, _ displayName: String) throws {
            try container.put(name, "change")
            try container.put(id, "application")
            try container.put(displayName, "name")
        }
        func window(_ name: String, _ id: WindowID, title: String?) throws {
            try container.put(name, "change")
            try container.put(id, "window")
            try container.putIfPresent(title, "title")
        }
        func element(_ name: String, _ id: ElementID, summary: String) throws {
            try container.put(name, "change")
            try container.put(id, "element")
            try container.put(summary, "summary")
        }

        switch self {
        case .applicationLaunched(let id, let name): try application("applicationLaunched", id, name)
        case .applicationTerminated(let id, let name): try application("applicationTerminated", id, name)
        case .applicationActivated(let id, let name): try application("applicationActivated", id, name)
        case .applicationDeactivated(let id, let name): try application("applicationDeactivated", id, name)
        case .applicationHidden(let id, let name): try application("applicationHidden", id, name)
        case .applicationUnhidden(let id, let name): try application("applicationUnhidden", id, name)

        case .windowOpened(let id, let title): try window("windowOpened", id, title: title)
        case .windowClosed(let id, let title): try window("windowClosed", id, title: title)
        case .modalPresented(let id, let title): try window("modalPresented", id, title: title)
        case .modalDismissed(let id, let title): try window("modalDismissed", id, title: title)

        case .windowFocusChanged(let id, let previous):
            try container.put("windowFocusChanged", "change")
            try container.putIfPresent(id, "window")
            try container.putIfPresent(previous, "previous")
        case .windowTitleChanged(let id, let title, let previous):
            try container.put("windowTitleChanged", "change")
            try container.put(id, "window")
            try container.putIfPresent(title, "title")
            try container.putIfPresent(previous, "previous")
        case .windowMoved(let id, let frame):
            try container.put("windowMoved", "change")
            try container.put(id, "window")
            try container.putIfPresent(frame, "frame")
        case .windowResized(let id, let frame):
            try container.put("windowResized", "change")
            try container.put(id, "window")
            try container.putIfPresent(frame, "frame")
        case .windowMinimized(let id):
            try container.put("windowMinimized", "change")
            try container.put(id, "window")
        case .windowDeminiaturized(let id):
            try container.put("windowDeminiaturized", "change")
            try container.put(id, "window")

        case .elementAppeared(let id, let summary): try element("elementAppeared", id, summary: summary)
        case .elementDisappeared(let id, let summary): try element("elementDisappeared", id, summary: summary)

        case .elementValueChanged(let id, let value, let previous):
            try container.put("elementValueChanged", "change")
            try container.put(id, "element")
            try container.putIfPresent(value, "value")
            try container.putIfPresent(previous, "previous")
        case .elementEnabledChanged(let id, let isEnabled):
            try container.put("elementEnabledChanged", "change")
            try container.put(id, "element")
            try container.put(isEnabled, "isEnabled")
        case .elementFocusChanged(let id, let previous):
            try container.put("elementFocusChanged", "change")
            try container.putIfPresent(id, "element")
            try container.putIfPresent(previous, "previous")
        case .elementTitleChanged(let id, let title, let previous):
            try container.put("elementTitleChanged", "change")
            try container.put(id, "element")
            try container.putIfPresent(title, "title")
            try container.putIfPresent(previous, "previous")

        case .processCompleted(let command, let exitCode):
            try container.put("processCompleted", "change")
            try container.put(command, "command")
            try container.put(exitCode, "exitCode")
        case .fileChanged(let path):
            try container.put("fileChanged", "change")
            try container.put(path, "path")
        case .adapterEvent(let adapter, let kind, let detail):
            try container.put("adapterEvent", "change")
            try container.put(adapter, "adapter")
            try container.put(kind, "kind")
            try container.put(detail, "detail")
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: AnyCodingKey.self)

        guard let name = container.tag("change") else {
            self = try StateChange(legacyFrom: decoder)
            return
        }

        func applicationID() throws -> ApplicationID { try container.required(ApplicationID.self, "application") }
        func displayName() throws -> String { try container.optional(String.self, "name") ?? "" }
        func windowID() throws -> WindowID { try container.required(WindowID.self, "window") }
        func elementID() throws -> ElementID { try container.required(ElementID.self, "element") }
        func title() throws -> String? { try container.optional(String.self, "title") }

        switch name {
        case "applicationLaunched": self = .applicationLaunched(try applicationID(), name: try displayName())
        case "applicationTerminated": self = .applicationTerminated(try applicationID(), name: try displayName())
        case "applicationActivated": self = .applicationActivated(try applicationID(), name: try displayName())
        case "applicationDeactivated": self = .applicationDeactivated(try applicationID(), name: try displayName())
        case "applicationHidden": self = .applicationHidden(try applicationID(), name: try displayName())
        case "applicationUnhidden": self = .applicationUnhidden(try applicationID(), name: try displayName())

        case "windowOpened": self = .windowOpened(try windowID(), title: try title())
        case "windowClosed": self = .windowClosed(try windowID(), title: try title())
        case "modalPresented": self = .modalPresented(try windowID(), title: try title())
        case "modalDismissed": self = .modalDismissed(try windowID(), title: try title())
        case "windowFocusChanged":
            self = .windowFocusChanged(
                try container.optional(WindowID.self, "window"),
                previous: try container.optional(WindowID.self, "previous")
            )
        case "windowTitleChanged":
            self = .windowTitleChanged(
                try windowID(), title: try title(),
                previous: try container.optional(String.self, "previous")
            )
        case "windowMoved":
            self = .windowMoved(try windowID(), frame: try container.optional(RobotRect.self, "frame"))
        case "windowResized":
            self = .windowResized(try windowID(), frame: try container.optional(RobotRect.self, "frame"))
        case "windowMinimized": self = .windowMinimized(try windowID())
        case "windowDeminiaturized": self = .windowDeminiaturized(try windowID())

        case "elementAppeared":
            self = .elementAppeared(try elementID(), summary: try container.optional(String.self, "summary") ?? "")
        case "elementDisappeared":
            self = .elementDisappeared(try elementID(), summary: try container.optional(String.self, "summary") ?? "")
        case "elementValueChanged":
            self = .elementValueChanged(
                try elementID(),
                value: try container.optional(ElementValue.self, "value"),
                previous: try container.optional(ElementValue.self, "previous")
            )
        case "elementEnabledChanged":
            self = .elementEnabledChanged(try elementID(), isEnabled: try container.required(Bool.self, "isEnabled"))
        case "elementFocusChanged":
            self = .elementFocusChanged(
                try container.optional(ElementID.self, "element"),
                previous: try container.optional(ElementID.self, "previous")
            )
        case "elementTitleChanged":
            self = .elementTitleChanged(
                try elementID(), title: try title(),
                previous: try container.optional(String.self, "previous")
            )

        case "processCompleted":
            self = .processCompleted(
                command: try container.required(String.self, "command"),
                exitCode: try container.required(Int32.self, "exitCode")
            )
        case "fileChanged":
            self = .fileChanged(path: try container.required(String.self, "path"))
        case "adapterEvent":
            self = .adapterEvent(
                adapter: try container.required(String.self, "adapter"),
                kind: try container.required(String.self, "kind"),
                detail: try container.optional(String.self, "detail") ?? ""
            )
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown state change \"\(name)\""
            ))
        }
    }

    private init(legacyFrom decoder: any Decoder) throws {
        let (name, body) = try WireCoding.legacyBody(decoder)

        func app() throws -> ApplicationID { try WireCoding.legacyField(ApplicationID.self, body, "_0") }
        func appName() -> String { WireCoding.legacyOptionalField(String.self, body, "name") ?? "" }
        func win() throws -> WindowID { try WireCoding.legacyField(WindowID.self, body, "_0") }
        func element() throws -> ElementID { try WireCoding.legacyField(ElementID.self, body, "_0") }
        func legacyTitle() -> String? { WireCoding.legacyOptionalField(String.self, body, "title") }

        switch name {
        case "applicationLaunched": self = .applicationLaunched(try app(), name: appName())
        case "applicationTerminated": self = .applicationTerminated(try app(), name: appName())
        case "applicationActivated": self = .applicationActivated(try app(), name: appName())
        case "applicationDeactivated": self = .applicationDeactivated(try app(), name: appName())
        case "applicationHidden": self = .applicationHidden(try app(), name: appName())
        case "applicationUnhidden": self = .applicationUnhidden(try app(), name: appName())
        case "windowOpened": self = .windowOpened(try win(), title: legacyTitle())
        case "windowClosed": self = .windowClosed(try win(), title: legacyTitle())
        case "modalPresented": self = .modalPresented(try win(), title: legacyTitle())
        case "modalDismissed": self = .modalDismissed(try win(), title: legacyTitle())
        case "windowFocusChanged":
            self = .windowFocusChanged(
                WireCoding.legacyOptionalField(WindowID.self, body, "_0"),
                previous: WireCoding.legacyOptionalField(WindowID.self, body, "previous")
            )
        case "windowTitleChanged":
            self = .windowTitleChanged(
                try win(), title: legacyTitle(),
                previous: WireCoding.legacyOptionalField(String.self, body, "previous")
            )
        case "windowMoved":
            self = .windowMoved(try win(), frame: WireCoding.legacyOptionalField(RobotRect.self, body, "frame"))
        case "windowResized":
            self = .windowResized(try win(), frame: WireCoding.legacyOptionalField(RobotRect.self, body, "frame"))
        case "windowMinimized": self = .windowMinimized(try win())
        case "windowDeminiaturized": self = .windowDeminiaturized(try win())
        case "elementAppeared":
            self = .elementAppeared(try element(), summary: WireCoding.legacyOptionalField(String.self, body, "summary") ?? "")
        case "elementDisappeared":
            self = .elementDisappeared(try element(), summary: WireCoding.legacyOptionalField(String.self, body, "summary") ?? "")
        case "elementValueChanged":
            self = .elementValueChanged(
                try element(),
                value: WireCoding.legacyOptionalField(ElementValue.self, body, "value"),
                previous: WireCoding.legacyOptionalField(ElementValue.self, body, "previous")
            )
        case "elementEnabledChanged":
            self = .elementEnabledChanged(
                try element(),
                isEnabled: WireCoding.legacyOptionalField(Bool.self, body, "isEnabled") ?? true
            )
        case "elementFocusChanged":
            self = .elementFocusChanged(
                WireCoding.legacyOptionalField(ElementID.self, body, "_0"),
                previous: WireCoding.legacyOptionalField(ElementID.self, body, "previous")
            )
        case "elementTitleChanged":
            self = .elementTitleChanged(
                try element(), title: legacyTitle(),
                previous: WireCoding.legacyOptionalField(String.self, body, "previous")
            )
        case "processCompleted":
            self = .processCompleted(
                command: try WireCoding.legacyField(String.self, body, "command"),
                exitCode: try WireCoding.legacyField(Int32.self, body, "exitCode")
            )
        case "fileChanged":
            self = .fileChanged(path: try WireCoding.legacyField(String.self, body, "path"))
        case "adapterEvent":
            self = .adapterEvent(
                adapter: try WireCoding.legacyField(String.self, body, "adapter"),
                kind: try WireCoding.legacyField(String.self, body, "kind"),
                detail: WireCoding.legacyOptionalField(String.self, body, "detail") ?? ""
            )
        default:
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "unknown legacy state change \"\(name)\""
            ))
        }
    }
}
