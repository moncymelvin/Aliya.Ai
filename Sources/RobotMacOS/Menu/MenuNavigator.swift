import ApplicationServices
import Foundation
import RobotKit

/// Resolves a menu path one level at a time, touching only the items along it.
///
/// An application's menu bar is a tree of thousands of nodes — Xcode's is over four thousand —
/// and essentially none of it is on screen. Materialising it to find "File → Export" would cost
/// more than every other kind of observation the robot performs put together, which is why the
/// perception layer refuses to walk into menus at all (`AXRoleMapping.shouldSkipChildren`).
///
/// So this walks lazily. For each component of the path it reads the *immediate children* of the
/// current menu, matches them semantically, and descends into the winner. A three-component path
/// in Xcode reads perhaps sixty items instead of four thousand.
///
/// ## Reading a menu without opening it
///
/// AppKit publishes an `NSMenu`'s structure through accessibility whether or not the menu is
/// visible, so the common case costs nothing on screen: the user sees no menus flash open. Some
/// menus are populated only when they are about to be shown (`menuNeedsUpdate:`), and those come
/// back empty. For those — and only those — the navigator opens the parent, re-reads, and closes
/// it again if no action follows. `MenuResolution.requiredOpening` says which happened.
public struct MenuNavigator: Sendable {

    /// How good a match has to be before it is taken.
    ///
    /// Deliberately high. Choosing the wrong menu item is not like choosing the wrong button —
    /// "Close" versus "Close All", "Export" versus "Export Selected" — and reporting a path as
    /// unresolvable is a far better failure than confidently doing something else.
    public static let minimumScore = 0.62

    private let logger: RobotLogger
    private let messagingTimeout: Float

    public init(logger: RobotLogger = .disabled, messagingTimeout: Float = 1.5) {
        self.logger = logger
        self.messagingTimeout = messagingTimeout
    }

    // MARK: - Reading

    /// The immediate children of a menu path, without pressing anything.
    ///
    /// `path` empty lists the menu bar itself. This is how a caller discovers what is available,
    /// and how the robot answers "what can I do here" without a tree walk.
    public func describe(
        application: SystemApplicationInfo,
        path: [String]
    ) throws -> [MenuItemDescriptor] {
        let element = AXBridge.application(pid: application.processIdentifier)
        AXBridge.setMessagingTimeout(element, seconds: messagingTimeout)

        guard let menuBar = AXBridge.element(element, kAXMenuBarAttribute as CFString) else {
            throw RobotError.menuPathNotFound(
                application: application.localizedName, path: path, failedAt: 0, candidates: []
            )
        }

        var container = menuBar
        var opened: [AXElement] = []
        defer { closeAll(opened) }

        for (index, component) in path.enumerated() {
            let reading = readItems(of: container, openingIfEmpty: index > 0)
            if reading.opened, let element = reading.openedElement { opened.append(element) }

            guard let match = bestMatch(for: component, among: reading.items) else {
                throw RobotError.menuPathNotFound(
                    application: application.localizedName,
                    path: path,
                    failedAt: index,
                    candidates: reading.items.map(\.descriptor.title)
                )
            }
            guard let submenu = AXBridge.elements(match.item.element, kAXChildrenAttribute as CFString).first else {
                // A leaf. Describing a path that ends at one is not an error — it just has no
                // children — so report the item itself rather than nothing.
                return [match.item.descriptor]
            }
            container = submenu
        }

        return readItems(of: container, openingIfEmpty: !path.isEmpty).items.map(\.descriptor)
    }

    /// Resolve a full path, leaving the final item selected but not pressed.
    ///
    /// `openingMenus` presses each menu on the way down, so the target is pressed while its menu
    /// is actually open on screen. Most applications act on `AXPress` without that — Finder does —
    /// but some do not: Chrome's "Allow JavaScript from Apple Events" accepts the press and
    /// changes nothing unless its menu was open. Opening is visible to the user, so it is the
    /// second attempt rather than the first.
    public func resolve(
        application: SystemApplicationInfo,
        path: [String],
        openingMenus: Bool = false
    ) throws -> (resolution: MenuResolution, element: AXElement) {
        guard !path.isEmpty else {
            throw RobotError.invalidArgument("a menu path needs at least one component")
        }

        let element = AXBridge.application(pid: application.processIdentifier)
        AXBridge.setMessagingTimeout(element, seconds: messagingTimeout)

        guard let menuBar = AXBridge.element(element, kAXMenuBarAttribute as CFString) else {
            throw RobotError.menuPathNotFound(
                application: application.localizedName, path: path, failedAt: 0, candidates: []
            )
        }

        var container = menuBar
        var resolved: [MenuItemDescriptor] = []
        var scores: [Double] = []
        var requiredOpening = false
        /// Menus this navigator opened and must close again if it does not press anything.
        var opened: [AXElement] = []

        for (index, component) in path.enumerated() {
            let reading = readItems(of: container, openingIfEmpty: index > 0)
            if reading.opened, let parent = reading.openedElement {
                requiredOpening = true
                opened.append(parent)
            }

            guard let match = bestMatch(for: component, among: reading.items) else {
                closeAll(opened)
                throw RobotError.menuPathNotFound(
                    application: application.localizedName,
                    path: path,
                    failedAt: index,
                    candidates: reading.items.map(\.descriptor.title)
                )
            }

            resolved.append(match.item.descriptor)
            scores.append(match.score)

            // Verified at every component, not only at the end. A path that passes through a
            // disabled item cannot lead anywhere, and finding that out at the last step means
            // having opened menus for nothing.
            guard match.item.descriptor.isEnabled else {
                closeAll(opened)
                throw RobotError.elementNotActionable(
                    element: "menu item \"\(match.item.descriptor.title)\"",
                    requested: "select (the item is disabled in \(application.localizedName))"
                )
            }

            if index == path.count - 1 {
                // The caller presses this. Anything we opened stays open until it does — closing
                // now would dismiss the very item about to be pressed.
                return (
                    MenuResolution(
                        application: application.localizedName,
                        requestedPath: path,
                        resolved: resolved,
                        scores: scores,
                        requiredOpening: requiredOpening
                    ),
                    match.item.element
                )
            }

            // Open it, if the caller asked for that. Pressing the *item* is what opens a menu;
            // pressing the menu itself does nothing. Done before descending, so the submenu is
            // genuinely on screen by the time its children are read.
            if openingMenus, AXBridge.actionNames(match.item.element).contains(kAXPressAction) {
                try? AXBridge.perform(match.item.element, action: kAXPressAction)
                usleep(150_000)
                requiredOpening = true
                opened.append(match.item.element)
            }

            guard match.item.descriptor.hasSubmenu,
                  let submenu = AXBridge.elements(match.item.element, kAXChildrenAttribute as CFString).first else {
                closeAll(opened)
                throw RobotError.menuPathNotFound(
                    application: application.localizedName,
                    path: path,
                    failedAt: index + 1,
                    candidates: []
                )
            }
            container = submenu
        }

        closeAll(opened)
        throw RobotError.menuPathNotFound(
            application: application.localizedName, path: path, failedAt: path.count, candidates: []
        )
    }

    /// Close any menus this navigator had to open. Best effort — a menu left open is a nuisance,
    /// not a failure, and it must never mask the result of the action.
    public func dismissOpenMenus(application: SystemApplicationInfo) {
        let element = AXBridge.application(pid: application.processIdentifier)
        AXBridge.setMessagingTimeout(element, seconds: messagingTimeout)
        guard let menuBar = AXBridge.element(element, kAXMenuBarAttribute as CFString) else { return }
        for item in AXBridge.elements(menuBar, kAXChildrenAttribute as CFString) {
            guard AXBridge.actionNames(item).contains(kAXCancelAction) else { continue }
            try? AXBridge.perform(item, action: kAXCancelAction)
        }
    }

    private func closeAll(_ opened: [AXElement]) {
        for element in opened {
            try? AXBridge.perform(element, action: kAXCancelAction)
        }
    }

    // MARK: - One level

    struct Item {
        let descriptor: MenuItemDescriptor
        let element: AXElement
    }

    private struct Reading {
        var items: [Item]
        var opened: Bool
        var openedElement: AXElement?
    }

    /// Read one menu's immediate children.
    ///
    /// `openingIfEmpty` covers menus that populate themselves only when shown. Pressing the parent
    /// is visible to the user, so it is done only when the structural read produced nothing.
    private func readItems(of container: AXElement, openingIfEmpty: Bool, force: Bool = false) -> Reading {
        var items = children(of: container)
        guard force || (items.isEmpty && openingIfEmpty) else {
            return Reading(items: items, opened: false, openedElement: nil)
        }

        // Some applications build a menu in `menuNeedsUpdate:`, so the structural read is empty
        // until it is shown. Opening it is the only way to see inside.
        guard AXBridge.actionNames(container).contains(kAXPressAction) else {
            return Reading(items: [], opened: false, openedElement: nil)
        }
        try? AXBridge.perform(container, action: kAXPressAction)
        // AppKit populates the menu on the main thread in response to the press; a short wait is
        // the difference between reading it and reading nothing.
        usleep(120_000)
        items = children(of: container)
        return Reading(items: items, opened: true, openedElement: container)
    }

    /// The menu entries directly inside a container, skipping separators.
    private func children(of container: AXElement) -> [Item] {
        var raw = AXBridge.elements(container, kAXChildrenAttribute as CFString)

        // A menu bar item's entries live one level down, inside its `AXMenu` child. Descending
        // through that is what makes `["File", "Export"]` mean what a person means by it rather
        // than `["File", "File", "Export"]`.
        if raw.count == 1,
           AXBridge.string(raw[0], kAXRoleAttribute as CFString) == kAXMenuRole {
            raw = AXBridge.elements(raw[0], kAXChildrenAttribute as CFString)
        }

        var items: [Item] = []
        items.reserveCapacity(raw.count)
        for (index, element) in raw.enumerated() {
            let attributes = AXBridge.attributes(element, Self.itemAttributes)
            let rawRole = AXBridge.asString(attributes[0]) ?? kAXMenuItemRole
            let title = AXBridge.asString(attributes[1]) ?? ""
            // A separator has no title and nothing to select. Keeping them would make every
            // index in a descriptor wrong for a caller counting entries.
            guard !title.isEmpty else { continue }

            let submenuChildren = AXBridge.asElements(attributes[2])
            let shortcut = Self.shortcut(
                key: AXBridge.asString(attributes[4]),
                modifiers: (attributes[5] as? NSNumber)?.intValue,
                virtualKey: (attributes[6] as? NSNumber)?.intValue
            )

            items.append(Item(
                descriptor: MenuItemDescriptor(
                    title: title,
                    index: index,
                    isEnabled: AXBridge.asBool(attributes[3]) ?? true,
                    hasSubmenu: !submenuChildren.isEmpty
                        || AXBridge.asString(attributes[7]).map { !$0.isEmpty } ?? false,
                    keyboardShortcut: shortcut,
                    markCharacter: AXBridge.asString(attributes[8]),
                    role: AXRoleMapping.role(for: rawRole, subrole: nil)
                ),
                element: element
            ))
        }
        return items
    }

    /// Attributes read for every menu entry, in one batched call. Order is the contract with
    /// `children(of:)` above.
    private static var itemAttributes: [CFString] {
        [
            kAXRoleAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXChildrenAttribute as CFString,
            kAXEnabledAttribute as CFString,
            "AXMenuItemCmdChar" as CFString,
            "AXMenuItemCmdModifiers" as CFString,
            "AXMenuItemCmdVirtualKey" as CFString,
            "AXMenuItemPrimaryUIElement" as CFString,
            "AXMenuItemMarkChar" as CFString,
        ]
    }

    // MARK: - Matching

    struct Match {
        let item: Item
        let score: Double
    }

    /// Choose the entry a person asking for `query` meant.
    ///
    /// Menu titles carry decoration a person leaves out — an ellipsis on anything that opens a
    /// dialog, a trailing keyboard hint, an em dash. "export" should find "Export…"; it should
    /// not find "Export All…" when "Export…" is right there.
    func bestMatch(for query: String, among items: [Item]) -> Match? {
        let normalizedQuery = StringMatching.normalize(query)
        guard !normalizedQuery.isEmpty else { return nil }

        var best: Match?
        for item in items {
            let title = StringMatching.normalize(item.descriptor.title)
            let score: Double
            if title == normalizedQuery {
                // An exact title wins outright, before any fuzziness can prefer something longer.
                score = 1.0
            } else {
                var candidate = StringMatching.fuzzyScore(query: normalizedQuery, candidate: title)
                // A shorter title that contains the query is closer to what was asked for than a
                // longer one that also contains it: "Export…" over "Export All Pages…".
                if title.hasPrefix(normalizedQuery) {
                    candidate = max(candidate, 0.9 - Double(title.count - normalizedQuery.count) * 0.01)
                }
                score = candidate
            }
            guard score >= Self.minimumScore else { continue }
            if let current = best, current.score >= score {
                // A tie goes to the earlier item, which is the one a person reading the menu
                // top-to-bottom would land on first.
                continue
            }
            best = Match(item: item, score: score)
        }
        return best
    }

    /// Render a menu item's keyboard equivalent the way the menu shows it.
    static func shortcut(key: String?, modifiers: Int?, virtualKey: Int?) -> String? {
        // Modifiers without a key are not a shortcut. Menu *bar* items report a modifier mask of
        // zero, and reading that as "⌘" put a command symbol next to every top-level menu.
        let character: String?
        if let key, !key.isEmpty, key != "\u{10}" {
            character = key.uppercased()
        } else if let virtualKey, let named = virtualKeyNames[virtualKey] {
            character = named
        } else {
            character = nil
        }
        guard let character else { return nil }

        var symbols = ""
        // AppKit's mask, in the order menus display them.
        if let modifiers {
            if modifiers & 0x04 != 0 { symbols += "⌃" }
            if modifiers & 0x02 != 0 { symbols += "⌥" }
            if modifiers & 0x01 != 0 { symbols += "⇧" }
            // Bit 3 set means command is *absent*; menus almost always include it.
            if modifiers & 0x08 == 0 { symbols += "⌘" }
        }
        return symbols + character
    }

    /// The keys menus show as glyphs rather than characters.
    private static let virtualKeyNames: [Int: String] = [
        0x24: "↩", 0x30: "⇥", 0x31: "Space", 0x33: "⌫", 0x35: "⎋",
        0x75: "⌦", 0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑",
        0x73: "↖", 0x77: "↘", 0x74: "⇞", 0x79: "⇟",
        0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5", 0x61: "F6",
    ]
}
