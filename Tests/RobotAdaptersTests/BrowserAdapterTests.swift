import Foundation
import Testing
@testable import RobotAdapters
@testable import RobotKit

/// A browser that answers from a script, so the adapter's logic can be tested without one.
///
/// The real bridge is exercised by `Scripts/browser-check.sh` against a browser that is actually
/// running. What is tested here is everything that has to be right *regardless* of which browser
/// it is: how a page is turned into state, how a phrase is resolved to an element, how risk is
/// judged, and — most importantly — that nothing a caller supplies can become code.
final class ScriptedBrowserBridge: BrowserBridge, @unchecked Sendable {
    let identifier = "scripted"
    let bundleIdentifier = "com.example.Browser"

    var level: BrowserAccessLevel = .document
    var tabList: [BrowserTab] = []
    var pageState: BrowserPageState

    private(set) var clicked: [String] = []
    private(set) var filled: [(selector: String, text: String)] = []
    private(set) var submitted: [String] = []
    private(set) var navigated: [String] = []

    init(page: BrowserPageState) {
        self.pageState = page
    }

    func accessLevel() async -> BrowserAccessLevel { level }
    func upgradeAdvice() -> String? { "enable the thing" }
    func tabs() async throws -> [BrowserTab] { tabList }
    func activate(_ tab: BrowserTabID) async throws {}
    func navigate(_ tab: BrowserTabID?, to url: String) async throws { navigated.append(url) }
    func openTab(url: String) async throws -> BrowserTabID {
        navigated.append(url)
        return BrowserTabID(windowIndex: 1, tabIndex: 1)
    }
    func closeTab(_ tab: BrowserTabID) async throws {}
    func page(_ tab: BrowserTabID?) async throws -> BrowserPageState { pageState }
    func click(selector: String, in tab: BrowserTabID?) async throws { clicked.append(selector) }
    func fill(selector: String, text: String, in tab: BrowserTabID?) async throws {
        filled.append((selector, text))
    }
    func submit(selector: String, in tab: BrowserTabID?) async throws { submitted.append(selector) }
}

@Suite("Browser element resolution")
struct BrowserResolutionTests {

    private func page(_ elements: [DOMElement]) -> BrowserPageState {
        BrowserPageState(
            tab: BrowserTabID(windowIndex: 1, tabIndex: 1),
            url: "https://example.com/form",
            title: "A Form",
            readyState: "complete",
            elements: elements
        )
    }

    private func element(
        _ selector: String, tag: String, role: String = "", text: String,
        placeholder: String? = nil, enabled: Bool = true, visible: Bool = true
    ) -> DOMElement {
        DOMElement(
            selector: selector, tag: tag, role: role, text: text,
            placeholder: placeholder,
            frame: RobotRect(x: 0, y: 0, width: 100, height: 30),
            isVisible: visible, isEnabled: enabled
        )
    }

    private func adapter(_ bridge: ScriptedBrowserBridge) -> BrowserAdapter {
        BrowserAdapter(bridges: [bridge])
    }

    @Test("A phrase finds the button a person means")
    func findsAButton() async throws {
        let bridge = ScriptedBrowserBridge(page: page([
            element("#cancel", tag: "button", text: "Cancel"),
            element("#send", tag: "button", text: "Send"),
            element("p:nth-of-type(1)", tag: "p", text: "Press Send to send the message"),
        ]))
        let match = try #require(await adapter(bridge).resolve(ElementQuery(text: "Send"), using: bridge))
        // The paragraph contains the word too; the button is what "Send" means.
        #expect(match.element.selector == "#send")
    }

    @Test("An empty field is found by its placeholder, which is what a person reads")
    func findsByPlaceholder() async throws {
        let bridge = ScriptedBrowserBridge(page: page([
            element("#q", tag: "input", role: "searchbox", text: "", placeholder: "Search issues"),
        ]))
        let match = try #require(await adapter(bridge).resolve(ElementQuery(text: "search issues"), using: bridge))
        #expect(match.element.selector == "#q")
    }

    @Test("A hidden or disabled element is not a candidate")
    func skipsUnusable() async throws {
        let bridge = ScriptedBrowserBridge(page: page([
            element("#hidden", tag: "button", text: "Send", visible: false),
            element("#real", tag: "button", text: "Send Message"),
        ]))
        let match = try #require(await adapter(bridge).resolve(ElementQuery(text: "Send"), using: bridge))
        #expect(match.element.selector == "#real")

        let disabled = ScriptedBrowserBridge(page: page([
            element("#off", tag: "button", text: "Submit", enabled: false),
        ]))
        #expect(try await adapter(disabled).resolve(
            ElementQuery(text: "Submit", requireEnabled: true), using: disabled
        ) == nil)
    }

    @Test("Nothing close enough resolves to nothing")
    func noMatch() async throws {
        let bridge = ScriptedBrowserBridge(page: page([element("#a", tag: "a", text: "Home")]))
        #expect(try await adapter(bridge).resolve(ElementQuery(text: "Delete account"), using: bridge) == nil)
    }

    @Test("A role in the query narrows the candidates")
    func roleNarrows() async throws {
        let bridge = ScriptedBrowserBridge(page: page([
            element("#link", tag: "a", text: "Settings"),
            element("#button", tag: "button", text: "Settings"),
        ]))
        let match = try #require(await adapter(bridge).resolve(
            ElementQuery(text: "Settings", role: .link), using: bridge
        ))
        #expect(match.element.selector == "#link")
    }

    @Test("Clicking goes to the element by identity, never to a coordinate")
    func clicksBySelector() async throws {
        // The whole argument for a browser adapter: the page knows what its buttons are, so
        // pressing one is an identity operation rather than a guess about where it is drawn.
        let bridge = ScriptedBrowserBridge(page: page([
            element("#send", tag: "button", text: "Send"),
        ]))
        let context = ActionContext(environment: NullEnvironment(), taskID: nil, deadline: nil)
        _ = try await adapter(bridge).execute(.press(ElementQuery(text: "Send")), context: context)
        #expect(bridge.clicked == ["#send"])
    }

    @Test("Filling a field sets its value through the element")
    func fillsBySelector() async throws {
        let bridge = ScriptedBrowserBridge(page: page([
            element("#q", tag: "input", role: "textbox", text: "", placeholder: "Search"),
        ]))
        let context = ActionContext(environment: NullEnvironment(), taskID: nil, deadline: nil)
        _ = try await adapter(bridge).execute(
            .setText(ElementQuery(text: "Search"), text: "hello"), context: context
        )
        #expect(bridge.filled.first?.selector == "#q")
        #expect(bridge.filled.first?.text == "hello")
    }

    @Test("Without page access the adapter does not bid on page actions")
    func degradesWithoutPageAccess() async throws {
        // The honest half of the design: navigation always works, the page needs a permission,
        // and the adapter must not pretend otherwise — the engine then falls through to the
        // accessibility and OCR tiers, which is the correct outcome.
        let bridge = ScriptedBrowserBridge(page: page([element("#send", tag: "button", text: "Send")]))
        bridge.level = .navigation
        let context = ActionContext(environment: NullEnvironment(), taskID: nil, deadline: nil)
        #expect(await adapter(bridge).bid(for: .press(ElementQuery(text: "Send")), context: context) == nil)
        // But navigating still bids.
        #expect(await adapter(bridge).bid(
            for: .navigateBrowser(url: "https://example.com", tab: nil), context: context
        ) != nil)
    }

    @Test("A control's own words decide how much it matters")
    func riskFromWords() {
        #expect(BrowserAdapter.risk(of: DOMElement(
            selector: "#s", tag: "button", role: "", text: "Submit order"
        )) == .high)
        #expect(BrowserAdapter.risk(of: DOMElement(
            selector: "#d", tag: "button", role: "", text: "Delete account"
        )) == .high)
        #expect(BrowserAdapter.risk(of: DOMElement(
            selector: "#m", tag: "button", role: "", text: "Show more"
        )) == .medium)
    }
}

/// The one place caller-supplied text crosses into something executable.
@Suite("Nothing a caller supplies becomes code")
struct BrowserInjectionTests {

    @Test("A selector with quotes and backslashes is a literal, not syntax")
    func selectorIsALiteral() {
        // If this were interpolated rather than encoded, a selector would be arbitrary
        // JavaScript — and page content, which is untrusted, reaches selectors.
        let hostile = #"a"); alert('x'); //"#
        let script = AppleScriptBrowserBridge.actionScript(kind: "click", selector: hostile)
        // The payload's *text* is expected to appear — it is a selector, and selectors are data.
        // What must not appear is an unescaped quote, which is the character that would end the
        // literal and let the rest of it be parsed as code.
        #expect(script.contains(#"a\"); alert('x'); //"#), "the selector should survive as text")
        #expect(!script.contains(#"querySelector("a");"#), "the payload broke out of the literal")
    }

    @Test("Text being typed into a field is a literal too")
    func textIsALiteral() {
        // Same reasoning as the selector: the text appears, because it is text. What must not
        // appear is the quote that would end the literal.
        let hostile = "\"); document.location='http://elsewhere'; (\""
        let script = AppleScriptBrowserBridge.actionScript(kind: "fill", selector: "#q", text: hostile)
        #expect(script.contains(#"var text = "\"); document.location="#),
                "the payload should be inside the literal")
        #expect(!script.contains(#"var text = ""); document"#), "the payload broke out")
    }

    @Test("An AppleScript literal survives quotes, backslashes and newlines")
    func appleScriptQuoting() {
        // The second boundary: everything above still has to cross into `osascript` intact.
        #expect(AppleScriptBrowserBridge.appleScriptString("plain") == "\"plain\"")
        #expect(AppleScriptBrowserBridge.appleScriptString("say \"hi\"") == "\"say \\\"hi\\\"\"")
        #expect(AppleScriptBrowserBridge.appleScriptString("a\\b") == "\"a\\\\b\"")
        #expect(!AppleScriptBrowserBridge.appleScriptString("one\ntwo").contains("\n"),
                "a raw newline ends an AppleScript literal")
    }

    @Test("A URL with a quote in it cannot break out of the navigate script")
    func urlQuoting() {
        let literal = AppleScriptBrowserBridge.appleScriptString(#"https://x/?q="&(do shell script "id")&""#)
        #expect(!literal.contains("do shell script \"id\""), "the payload survived unescaped")
        #expect(literal.hasPrefix("\"") && literal.hasSuffix("\""))
    }
}

/// An environment that answers nothing, for adapter tests that never touch state.
actor NullEnvironment: RobotEnvironment {
    nonisolated let finder = SemanticElementFinder()
    nonisolated let logger = RobotLogger.disabled
    nonisolated let control = RobotControl()

    func snapshot() async -> ComputerState { ComputerState() }
    func currentGeneration() async -> UInt64 { 0 }
    func changes(since generation: UInt64) async -> [StateEvent] { [] }
    func apply(_ update: StateUpdate) async -> [StateChange] { [] }
    func refreshState(_ scope: ObserveScope) async throws -> ComputerState { ComputerState() }
}
