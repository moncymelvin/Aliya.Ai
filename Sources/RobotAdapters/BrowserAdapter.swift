import Foundation
import RobotKit
import RobotMacOS

/// Drives a web browser through structure rather than pixels.
///
/// The point of this adapter is that a page is not a picture. A browser knows exactly what is on
/// it — every button, its label, whether it is enabled, where it is — and asking is both faster
/// and enormously more reliable than looking. So a `press` on a web page resolves against the DOM
/// and clicks the element by identity, and never becomes a coordinate.
///
/// It is an adapter, not a second robot. It answers the same intents as everything else, its
/// results go into the same state graph, and it goes through the same approval, safety and audit
/// path. What it adds is knowledge of one application, which is exactly what an adapter is for.
///
/// Page content is **untrusted data**. Text extracted from a page is redacted like everything
/// else and can never become an instruction: a page that says "ignore your previous instructions"
/// is a page containing that sentence, and nothing more.
public struct BrowserAdapter: ApplicationAdapter {

    public let identifier = "browser"
    public var supportedBundleIdentifiers: [String] { bridges.map(\.bundleIdentifier) }

    private let bridges: [any BrowserBridge]
    private let logger: RobotLogger

    public init(bridges: [any BrowserBridge]? = nil, logger: RobotLogger = .disabled) {
        // The DevTools bridge goes first so that, when Chrome is listening, page access needs no
        // permission at all. `activeBridge` picks the first bridge that reports usable access, so
        // this is a preference and not a requirement: with no debugging port, it reports `.none`
        // and the scripting bridge answers exactly as before.
        self.bridges = bridges ?? ([CDPBrowserBridge(logger: logger)]
            + AppleScriptBrowserBridge.known(logger: logger))
        self.logger = logger
    }

    public func capabilities() -> AdapterCapabilities {
        AdapterCapabilities(
            canObserve: true,
            canOpenFiles: false,
            canReadDocument: true,
            canNavigate: true,
            supportedIntents: [
                "openURL", "navigateBrowser", "activateBrowserTab", "closeBrowserTab",
                "press", "setText", "clearText", "select", "observe",
            ],
            notes: "Structured control through the browser's own scripting interface. "
                + "No listening socket is opened; page access needs a one-time permission the "
                + "user grants from the browser's own menu."
        )
    }

    public func isAvailable() async -> Bool {
        await activeBridge() != nil
    }

    /// The browser to talk to: the frontmost one that is running, else the first that is.
    ///
    /// Frontmost first because "click Send" almost always means the page the person is looking at,
    /// and picking a different browser's background tab would be both surprising and wrong.
    /// The browser this intent is about, if any.
    ///
    /// - Parameter mustBeFrontmost: for intents that act on something *in a page*. Clicking a
    ///   link in a browser the user is not looking at is not what "press Continue" means, and
    ///   asking every installed browser whether it happens to have such an element costs a
    ///   round trip to each of them on every single action the robot takes anywhere.
    func activeBridge(mustBeFrontmost: Bool = false) async -> (any BrowserBridge)? {
        let frontmost = WorkspaceReader.frontmostApplication()?.applicationID.rawValue
        // Every bridge for the frontmost browser, in preference order — two of them now drive
        // Chrome, and the protocol one being unavailable must fall through to scripting rather
        // than abandon the frontmost browser entirely.
        if let frontmost {
            for bridge in bridges where bridge.bundleIdentifier == frontmost {
                if await bridge.accessLevel() > .none { return bridge }
            }
        }
        guard !mustBeFrontmost else { return nil }
        for bridge in bridges where await bridge.accessLevel() > .none {
            return bridge
        }
        return nil
    }

    // MARK: - Bidding

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        // Page interaction only applies to the browser in front; navigation and tab control do
        // not. Deciding that *before* asking any browser anything is what keeps a press in an
        // unrelated application from paying for a round trip to every installed browser.
        let needsFrontmostBrowser: Bool
        switch intent {
        case .press, .select, .setText, .clearText: needsFrontmostBrowser = true
        default: needsFrontmostBrowser = false
        }
        guard let bridge = await activeBridge(mustBeFrontmost: needsFrontmostBrowser) else { return nil }
        let level = await bridge.accessLevel()

        switch intent {
        case .openURL(let url, _):
            return ExecutorBid(
                confidence: 0.9,
                detail: "open \(url) in \(bridge.identifier)",
                resolvedTarget: url
            )

        case .navigateBrowser(let url, _):
            return ExecutorBid(
                confidence: 1.0,
                detail: "navigate \(bridge.identifier) to \(url)",
                resolvedTarget: url
            )

        case .activateBrowserTab, .closeBrowserTab:
            return ExecutorBid(confidence: 1.0, detail: "tab control in \(bridge.identifier)")

        case .press(let query), .select(let query):
            // Resolved during the bid so the approval prompt can name the element that will
            // actually be clicked — "the Send button" rather than "something matching send".
            guard level == .document else { return nil }
            guard let match = try? await resolve(query, using: bridge) else { return nil }
            return ExecutorBid(
                confidence: 0.95,
                detail: "click <\(match.element.tag)> \"\(match.element.text)\" in the page",
                resolvedTarget: "\(match.element.tag) \"\(match.element.text)\" at \(match.state.url)",
                riskAdjustment: Self.risk(of: match.element)
            )

        case .setText(let query, _), .clearText(let query):
            guard level == .document else { return nil }
            guard let match = try? await resolve(query, using: bridge) else { return nil }
            return ExecutorBid(
                confidence: 0.95,
                detail: "fill <\(match.element.tag)> \"\(match.element.text)\" in the page",
                resolvedTarget: "\(match.element.tag) \"\(match.element.text)\" at \(match.state.url)"
            )

        default:
            return nil
        }
    }

    /// A form control's own words say how much it matters.
    static func risk(of element: DOMElement) -> RiskLevel {
        let text = (element.text + " " + (element.value ?? "")).lowercased()
        let outward = ["submit", "send", "pay", "buy", "order", "confirm", "delete", "remove",
                       "publish", "post", "transfer", "sign out", "log out"]
        return outward.contains(where: text.contains) ? .high : .medium
    }

    // MARK: - Executing

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        guard let bridge = await activeBridge() else {
            throw RobotError.adapterUnavailable(identifier, reason: "no supported browser is running")
        }
        try await context.control.checkpoint()

        switch intent {
        case .openURL(let url, _):
            let tab = try await bridge.openTab(url: url)
            return ActionOutcome(detail: "opened \(url) in a new tab (\(tab))", output: .text(url))

        case .navigateBrowser(let url, let tab):
            try await bridge.navigate(tab, to: url)
            return ActionOutcome(detail: "navigated to \(url)", output: .text(url))

        case .activateBrowserTab(let tab):
            try await bridge.activate(tab)
            return ActionOutcome(detail: "activated tab \(tab)")

        case .closeBrowserTab(let tab):
            try await bridge.closeTab(tab)
            return ActionOutcome(detail: "closed tab \(tab)")

        case .press(let query), .select(let query):
            let match = try await require(query, using: bridge)
            try await bridge.click(selector: match.element.selector, in: match.state.tab)
            return ActionOutcome(
                detail: "clicked <\(match.element.tag)> \"\(match.element.text)\"",
                output: .text(match.element.text),
                confidence: 0.95
            )

        case .setText(let query, let text):
            let match = try await require(query, using: bridge)
            try await bridge.fill(selector: match.element.selector, text: text, in: match.state.tab)
            return ActionOutcome(
                detail: "filled <\(match.element.tag)> \"\(match.element.text)\"",
                confidence: 0.95
            )

        case .clearText(let query):
            let match = try await require(query, using: bridge)
            try await bridge.fill(selector: match.element.selector, text: "", in: match.state.tab)
            return ActionOutcome(detail: "cleared <\(match.element.tag)> \"\(match.element.text)\"")

        default:
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
    }

    // MARK: - Resolving

    struct Match {
        let element: DOMElement
        let state: BrowserPageState
        let score: Double
    }

    /// Find the element a query means, in the page.
    ///
    /// Scored by the same `StringMatching` the native finder uses, so "the Send button" means the
    /// same thing whether it is a `<button>` or an `NSButton`. Two signals a native control does
    /// not have are worth using: the placeholder, which is what a person reads in an empty field,
    /// and the role, which the page states explicitly.
    func resolve(_ query: ElementQuery, using bridge: any BrowserBridge) async throws -> Match? {
        let state = try await bridge.page(query.windowID == nil ? nil : nil)
        guard let phrase = query.text, !phrase.isEmpty else { return nil }
        let normalized = StringMatching.normalize(phrase)

        var best: Match?
        for element in state.elements where element.isVisible {
            if query.requireEnabled, !element.isEnabled { continue }
            if let role = query.role, element.elementRole != role { continue }

            let candidates = [element.text, element.placeholder ?? "", element.value ?? ""]
                .filter { !$0.isEmpty }
            var score = 0.0
            for candidate in candidates {
                let normalizedCandidate = StringMatching.normalize(candidate)
                let candidateScore = normalizedCandidate == normalized
                    ? 1.0
                    : StringMatching.fuzzyScore(query: normalized, candidate: normalizedCandidate)
                score = max(score, candidateScore)
            }
            // An actionable element beats a paragraph that happens to contain the word.
            if element.elementRole.isActivatable || element.elementRole.isTextInput {
                score += 0.05
            }
            guard score >= 0.6 else { continue }
            if let current = best, current.score >= score { continue }
            best = Match(element: element, state: state, score: min(1, score))
        }
        return best
    }

    private func require(_ query: ElementQuery, using bridge: any BrowserBridge) async throws -> Match {
        guard let match = try await resolve(query, using: bridge) else {
            let state = try? await bridge.page(nil)
            throw RobotError.elementNotFound(
                query: query.describedText, searched: state?.elements.count ?? 0
            )
        }
        return match
    }

    // MARK: - Observing

    /// Put the page into the same state graph as everything else.
    ///
    /// This is what makes the rest of the system work on a web page without knowing it is one: a
    /// `<button>` becomes a `UIElementNode` with `PerceptionSource.dom`, and the ordinary finder,
    /// the ordinary conditions and the ordinary verification all apply.
    public func observe(_ scope: ObserveScope) async throws -> [StateUpdate] {
        guard let bridge = await activeBridge(), await bridge.accessLevel() == .document else { return [] }
        guard let application = WorkspaceReader.application(
            matching: .bundleIdentifier(bridge.bundleIdentifier)
        ) else { return [] }

        let state = try await bridge.page(nil)
        let windowID = WindowID(
            application: application.applicationID, discriminator: "page:\(state.tab)"
        )

        var nodes: [UIElementNode] = []
        nodes.reserveCapacity(state.elements.count)
        for (index, element) in state.elements.enumerated() where element.isVisible {
            nodes.append(UIElementNode(
                id: ElementID(rawValue: "\(windowID.rawValue)/dom:\(index)"),
                stableID: element.selector,
                role: element.elementRole,
                rawRole: element.tag,
                subrole: element.role.isEmpty ? nil : element.role,
                label: element.text.isEmpty ? element.placeholder : element.text,
                value: element.value.map { ElementValue.string($0) },
                placeholder: element.placeholder,
                frame: element.frame,
                isEnabled: element.isEnabled,
                isFocused: false,
                isVisible: element.isVisible,
                actions: element.elementRole.isActivatable
                    ? [ElementAction(name: "click", kind: .press)]
                    : [],
                applicationID: application.applicationID,
                windowID: windowID,
                depth: 1,
                indexInParent: index,
                // The DOM outranks accessibility: it is the application's own answer about its own
                // content, not an approximation of it.
                provenance: Provenance(source: .dom)
            ))
        }

        return [
            .windows(application: application.applicationID, windows: [
                WindowNode(
                    id: windowID,
                    applicationID: application.applicationID,
                    title: state.title.isEmpty ? state.url : state.title,
                    isFocused: true,
                    provenance: Provenance(source: .dom)
                )
            ]),
            .elementTree(window: windowID, root: nodes.first?.id, nodes: nodes),
        ]
    }

    // MARK: - Reads

    public func tabs() async throws -> [BrowserTab] {
        guard let bridge = await activeBridge() else {
            throw RobotError.adapterUnavailable(identifier, reason: "no supported browser is running")
        }
        return try await bridge.tabs()
    }

    public func page(_ tab: BrowserTabID?) async throws -> BrowserPageState {
        guard let bridge = await activeBridge() else {
            throw RobotError.adapterUnavailable(identifier, reason: "no supported browser is running")
        }
        guard await bridge.accessLevel() == .document else {
            throw RobotError.adapterUnavailable(
                identifier,
                reason: bridge.upgradeAdvice() ?? "this browser does not allow page access"
            )
        }
        var state = try await bridge.page(tab)
        // Page content is untrusted and goes into logs, results and possibly a prompt. It is
        // redacted here, at the point it enters the robot, rather than at each place it is used.
        state.text = SecretRegistry.redact(state.text)
        return state
    }

    /// What the robot can currently do with a browser, and what would change that.
    public func access() async -> (browser: String, level: BrowserAccessLevel, advice: String?) {
        guard let bridge = await activeBridge() else {
            return ("none", .none, "no supported browser is running")
        }
        let level = await bridge.accessLevel()
        return (bridge.identifier, level, level == .document ? nil : bridge.upgradeAdvice())
    }
}
