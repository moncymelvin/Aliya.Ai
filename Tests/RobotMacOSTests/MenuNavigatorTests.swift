import AppKit
import Foundation
import Testing
@testable import RobotKit
@testable import RobotMacOS

/// Menu resolution, against the menus this machine actually has.
///
/// Finder is the target: it is always running, its menus are stable across macOS releases, and
/// nothing here selects anything with a side effect — that belongs in the acceptance script,
/// which does it deliberately and undoes it.
@Suite("Menu traversal", .serialized)
struct MenuNavigatorTests {

    private var finder: SystemApplicationInfo? {
        WorkspaceReader.application(matching: .name("Finder"))
    }

    private let navigator = MenuNavigator()

    @Test("The menu bar lists the application's top-level menus")
    func menuBar() throws {
        let application = try #require(finder, "Finder should always be running")
        let items = try navigator.describe(application: application, path: [])

        let titles = items.map(\.title)
        #expect(titles.contains("File"))
        #expect(titles.contains("Edit"))
        #expect(titles.contains("View"))
        // Every top-level menu opens something.
        #expect(items.allSatisfy { $0.hasSubmenu })
        // And none of them has a keyboard shortcut, whatever the modifier mask says.
        #expect(items.allSatisfy { $0.keyboardShortcut == nil })
    }

    @Test("One level down lists that menu's items, with their shortcuts")
    func oneLevel() throws {
        let application = try #require(finder)
        let items = try navigator.describe(application: application, path: ["File"])

        #expect(items.count > 5)
        let newWindow = try #require(items.first { $0.title.contains("New Finder Window") })
        #expect(newWindow.keyboardShortcut == "⌘N")
        #expect(newWindow.isEnabled)
        // Separators carry no title and are not entries a caller can choose.
        #expect(items.allSatisfy { !$0.title.isEmpty })
    }

    @Test("A nested path resolves without materialising the whole menu")
    func nestedPath() throws {
        let application = try #require(finder)
        let items = try navigator.describe(application: application, path: ["View", "Sort By"])
        #expect(items.map(\.title).contains("Name"))
        // A checkable item reports its state.
        #expect(items.contains { $0.markCharacter?.isEmpty == false })
    }

    @Test("Resolving names the item that would be pressed")
    func resolveNamesTheTarget() throws {
        let application = try #require(finder)
        let (resolution, _) = try navigator.resolve(application: application, path: ["File", "New Finder Window"])
        defer { navigator.dismissOpenMenus(application: application) }

        #expect(resolution.resolved.map(\.title) == ["File", "New Finder Window"])
        #expect(resolution.confidence > 0.9)
        #expect(resolution.describedText == "File → New Finder Window")
        // Finder publishes its menus without anything being opened on screen.
        #expect(!resolution.requiredOpening)
    }

    @Test("A near-miss resolves; a wrong path fails with what was available")
    func fuzzyAndFailure() throws {
        let application = try #require(finder)

        // A person types "file", not "File", and misses letters.
        let (resolution, _) = try navigator.resolve(application: application, path: ["fyle", "new finder window"])
        defer { navigator.dismissOpenMenus(application: application) }
        #expect(resolution.resolved.first?.title == "File")

        // And a path that is not there says what is, which is the only thing that makes the
        // failure actionable.
        do {
            _ = try navigator.resolve(application: application, path: ["File", "Definitely Not A Menu Item"])
            Issue.record("expected the path to fail")
        } catch let error as RobotError {
            guard case .menuPathNotFound(_, _, let failedAt, let candidates) = error else {
                Issue.record("expected menuPathNotFound, got \(error)")
                return
            }
            #expect(failedAt == 1)
            #expect(candidates.contains("New Finder Window"))
        }
    }

    @Test("A path through a menu that does not exist fails at the right component")
    func failsAtTheRightLevel() throws {
        let application = try #require(finder)
        do {
            _ = try navigator.resolve(application: application, path: ["Nonexistent", "Whatever"])
            Issue.record("expected the path to fail")
        } catch let error as RobotError {
            guard case .menuPathNotFound(_, _, let failedAt, let candidates) = error else {
                Issue.record("expected menuPathNotFound, got \(error)")
                return
            }
            #expect(failedAt == 0)
            #expect(candidates.contains("File"))
        }
    }

    @Test("Resolution is fast, because it does not walk the tree")
    func resolutionIsCheap() throws {
        // The whole reason this exists. Finder's menu bar holds several hundred items and
        // Xcode's several thousand; resolving a two-component path should touch neither.
        let application = try #require(finder)
        let started = ContinuousClock.now
        for _ in 0..<5 {
            _ = try navigator.resolve(application: application, path: ["File", "New Finder Window"])
        }
        let elapsed = started.duration(to: .now)
        navigator.dismissOpenMenus(application: application)
        #expect(elapsed < .seconds(3), "five resolutions took \(elapsed)")
    }
}

/// The parts that need no application at all.
@Suite("Menu matching and rendering")
struct MenuMatchingTests {

    private func items(_ titles: [String]) -> [MenuNavigator.Item] {
        titles.enumerated().map { index, title in
            MenuNavigator.Item(
                descriptor: MenuItemDescriptor(title: title, index: index),
                element: AXBridge.systemWide()
            )
        }
    }

    @Test("An exact title wins over a longer one that also contains it")
    func exactWins() {
        let navigator = MenuNavigator()
        let candidates = items(["Export All Pages…", "Export…", "Exported Items"])
        let match = navigator.bestMatch(for: "Export…", among: candidates)
        #expect(match?.item.descriptor.title == "Export…")
        #expect(match?.score == 1.0)
    }

    @Test("A person's phrasing finds the decorated title")
    func decorationIsIgnored() {
        // Menus decorate: an ellipsis on anything that opens a dialog, an em dash, a trailing
        // hint. People do not type those.
        let navigator = MenuNavigator()
        for (query, expected) in [
            ("export", "Export…"),
            ("save as", "Save As…"),
            ("new finder window", "New Finder Window"),
        ] {
            let candidates = items(["Export…", "Save As…", "New Finder Window", "Close All"])
            #expect(navigator.bestMatch(for: query, among: candidates)?.item.descriptor.title == expected)
        }
    }

    @Test("A shorter containing title is preferred over a longer one")
    func shorterContainingTitleWins() {
        // "Close" should not resolve to "Close All" while "Close Window" is on the menu.
        let navigator = MenuNavigator()
        let candidates = items(["Close All Windows", "Close Window"])
        #expect(navigator.bestMatch(for: "close window", among: candidates)?.item.descriptor.title == "Close Window")
    }

    @Test("Nothing close enough resolves to nothing")
    func noMatchIsNoMatch() {
        // Reporting a path as unresolvable is a much better failure than confidently choosing a
        // different menu item.
        let navigator = MenuNavigator()
        #expect(navigator.bestMatch(for: "quit everything now", among: items(["New Tab", "Print…"])) == nil)
        #expect(navigator.bestMatch(for: "", among: items(["File"])) == nil)
    }

    @Test("Keyboard shortcuts render the way the menu shows them")
    func shortcutRendering() {
        #expect(MenuNavigator.shortcut(key: "n", modifiers: 0, virtualKey: nil) == "⌘N")
        #expect(MenuNavigator.shortcut(key: "n", modifiers: 0x01, virtualKey: nil) == "⇧⌘N")
        #expect(MenuNavigator.shortcut(key: "o", modifiers: 0x02, virtualKey: nil) == "⌥⌘O")
        #expect(MenuNavigator.shortcut(key: "1", modifiers: 0x06, virtualKey: nil) == "⌃⌥⌘1")
        // A modifier mask with no key is not a shortcut — this is what put a ⌘ beside every
        // top-level menu.
        #expect(MenuNavigator.shortcut(key: nil, modifiers: 0, virtualKey: nil) == nil)
        #expect(MenuNavigator.shortcut(key: "", modifiers: 0x08, virtualKey: nil) == nil)
        #expect(MenuNavigator.shortcut(key: nil, modifiers: 0, virtualKey: 0x24) == "⌘↩")
    }

    @Test("A menu item's own words raise its risk")
    func riskFromTitle() {
        // A weak signal, deliberately: a wrong guess here only ever asks a human.
        #expect(MenuActionExecutor.risk(ofMenuItem: "Move to Trash") == .high)
        #expect(MenuActionExecutor.risk(ofMenuItem: "Delete Permanently") == .high)
        #expect(MenuActionExecutor.risk(ofMenuItem: "Send") == .high)
        #expect(MenuActionExecutor.risk(ofMenuItem: "Zoom") == .medium)
        #expect(MenuActionExecutor.risk(ofMenuItem: "New Finder Window") == .medium)
    }
}
