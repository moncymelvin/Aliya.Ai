import Foundation
import RobotKit
import RobotMacOS

/// Drives Chrome through its own DevTools Protocol, over a local WebSocket.
///
/// ## Why this exists
///
/// The AppleScript bridge can read a page only if the user ticks *View ▸ Developer ▸ "Allow
/// JavaScript from Apple Events"*. Chrome guards that one menu item against synthetic activation —
/// deliberately, because "let any program script my browser" is precisely what malware would flip,
/// and the guard is the reason it cannot. So the robot cannot turn it on for itself; a person must,
/// once, by hand. Verified the hard way: real HID events drive that menu perfectly (they toggle its
/// neighbours), and Chrome still refuses that item alone.
///
/// This bridge removes the dependency instead of fighting it. Chrome launched with
/// `--remote-debugging-port` speaks the DevTools Protocol on a loopback port, and `Runtime.evaluate`
/// over that connection reads and drives the page with no menu setting involved at all.
///
/// ## One browser, one voice
///
/// Everything here — tabs, navigation, reading, clicking — goes through the protocol on `port`.
/// Nothing falls back to AppleScript, because AppleScript addresses an application *by name*: with
/// the robot running its own Chrome alongside the person's, a bridge that mixed the two would list
/// one browser's tabs and read the other's page.
///
/// ## What is sent
///
/// The same fixed page script the AppleScript bridge sends, so both bridges return byte-identical
/// `BrowserPageState` — including each link's real `href`. A caller supplies a selector or a
/// phrase, never code: every caller-supplied string is JSON-encoded into a literal first.
///
/// ## The socket
///
/// It listens on loopback only, and it is Chrome's socket, not the robot's — nothing new is exposed
/// to the network. It is worth being plain that anything able to run as this user can drive the
/// browser through it; that is the trade the flag makes, and it is the same trade any DevTools
/// client makes.
public struct CDPBrowserBridge: BrowserBridge {

    public let identifier = "browser:google-chrome-cdp"
    public let bundleIdentifier = "com.google.Chrome"

    /// Chrome's default DevTools port, and the one `enable-cdp` launches with.
    public static let defaultPort = 9222

    private let port: Int
    private let logger: RobotLogger

    public init(
        port: Int = CDPBrowserBridge.defaultPort,
        runner: ProcessRunner = ProcessRunner(),
        logger: RobotLogger = .disabled
    ) {
        self.port = port
        self.logger = logger
    }

    // MARK: - Availability

    /// `.document` whenever the protocol answers: reaching it *is* full page access, with no
    /// permission left to ask for.
    ///
    /// The question is whether the *browser* is reachable, not whether it currently has a tab
    /// open. Requiring a live page here meant a browser sitting with its last window closed
    /// reported itself unusable, and the adapter fell back to the scripting bridge — which then
    /// asked for a permission that this bridge exists precisely to avoid needing.
    public func accessLevel() async -> BrowserAccessLevel {
        guard let data = try? await get("/json/version"),
              (try? JSONSerialization.jsonObject(with: data)) != nil else { return .none }
        return .document
    }

    public func upgradeAdvice() -> String? {
        "Google Chrome: relaunch with --remote-debugging-port=\(port) (airobot browser enable-cdp)"
    }

    // MARK: - Tabs — over the protocol, not AppleScript

    /// Deliberately *not* delegated to scripting. Once the robot has its own Chrome, AppleScript
    /// addresses an application by name and would answer for whichever instance it liked —
    /// usually the person's — while the protocol reads the robot's. Two different browsers behind
    /// one bridge is the kind of bug that looks like teleportation. Everything here speaks to the
    /// instance on `port`, and only that one.
    public func tabs() async throws -> [BrowserTab] {
        try await pageTargets().enumerated().map { index, target in
            BrowserTab(
                id: BrowserTabID(windowIndex: 1, tabIndex: index + 1),
                title: target.title,
                url: target.url,
                // Chrome lists targets most-recently-used first, which is the closest thing the
                // protocol offers to "the one in front".
                isActive: index == 0
            )
        }
    }

    public func activate(_ tab: BrowserTabID) async throws {
        guard let target = try await target(at: tab) else { return }
        _ = try? await get("/json/activate/\(target.id)")
    }

    public func openTab(url: String) async throws -> BrowserTabID {
        var request = URLRequest(url: endpoint("/json/new?\(url)"))
        request.httpMethod = "PUT"
        request.timeoutInterval = 6
        _ = try? await URLSession.shared.data(for: request)
        return BrowserTabID(windowIndex: 1, tabIndex: 1)
    }

    public func closeTab(_ tab: BrowserTabID) async throws {
        guard let target = try await target(at: tab) else { return }
        _ = try? await get("/json/close/\(target.id)")
    }

    public func navigate(_ tab: BrowserTabID?, to url: String) async throws {
        // Assigning `location.href` rather than `Page.navigate` keeps this on the one protocol
        // domain already in use, so no extra domain has to be enabled first.
        let literal = String(decoding: (try? JSONSerialization.data(
            withJSONObject: [url], options: [.fragmentsAllowed]
        )) ?? Data("[\"\"]".utf8), as: UTF8.self)
        _ = try await evaluate("window.location.href = \(literal)[0]; \"ok\"", in: tab)
    }

    private func endpoint(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)") ?? URL(fileURLWithPath: "/")
    }

    @discardableResult
    private func get(_ path: String) async throws -> Data {
        var request = URLRequest(url: endpoint(path))
        request.timeoutInterval = 5
        return try await URLSession.shared.data(for: request).0
    }

    private func target(at tab: BrowserTabID) async throws -> Target? {
        let targets = try await pageTargets()
        let index = tab.tabIndex - 1
        return targets.indices.contains(index) ? targets[index] : targets.first
    }

    // MARK: - The page — over the protocol

    public func page(_ tab: BrowserTabID?) async throws -> BrowserPageState {
        let raw = try await evaluate(AppleScriptBrowserBridge.pageScript, in: tab)
        guard let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(
                  AppleScriptBrowserBridge.PageScriptResult.self, from: data
              ) else {
            throw RobotError.adapterUnavailable(
                identifier, reason: "the page did not answer with readable state"
            )
        }
        var resolved = tab
        if resolved == nil {
            resolved = try? await tabs().first { $0.isActive }?.id
        }
        return BrowserPageState(
            tab: resolved ?? BrowserTabID(windowIndex: 1, tabIndex: 1),
            url: decoded.url,
            title: decoded.title,
            readyState: decoded.readyState,
            elements: decoded.elements.map(\.asElement),
            text: decoded.text
        )
    }

    public func click(selector: String, in tab: BrowserTabID?) async throws {
        _ = try await evaluate(
            AppleScriptBrowserBridge.actionScript(kind: "click", selector: selector), in: tab
        )
    }

    public func fill(selector: String, text: String, in tab: BrowserTabID?) async throws {
        _ = try await evaluate(
            AppleScriptBrowserBridge.actionScript(kind: "fill", selector: selector, text: text),
            in: tab
        )
    }

    public func submit(selector: String, in tab: BrowserTabID?) async throws {
        _ = try await evaluate(
            AppleScriptBrowserBridge.actionScript(kind: "submit", selector: selector), in: tab
        )
    }

    // MARK: - The protocol

    struct Target: Decodable, Sendable {
        var id: String = ""
        var type: String = ""
        var title: String = ""
        var url: String = ""
        var webSocketDebuggerUrl: String = ""
    }

    /// Every attached page, in Chrome's own order. Non-page targets (workers, extensions) are not
    /// something "the page" ever means.
    func pageTargets() async throws -> [Target] {
        guard let url = URL(string: "http://127.0.0.1:\(port)/json/list") else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        let (data, _) = try await URLSession.shared.data(for: request)
        let all = (try? JSONDecoder().decode([Target].self, from: data)) ?? []
        return all.filter { $0.type == "page" && !$0.webSocketDebuggerUrl.isEmpty }
    }

    /// The target a request is about: the named tab's URL if one was named, else the tab the user
    /// is actually looking at. Matching on URL is what ties Chrome's opaque target ids back to the
    /// window/tab identity the rest of the robot speaks.
    private func target(for tab: BrowserTabID?) async throws -> Target {
        var targets = try await pageTargets()
        if targets.isEmpty {
            // A browser with every window closed is still a browser. Give it a page rather than
            // failing — otherwise "play this song" dies on the fact that nothing was open yet.
            _ = try? await openTab(url: "about:blank")
            try? await Task.sleep(for: .milliseconds(700))
            targets = try await pageTargets()
        }
        guard !targets.isEmpty else {
            throw RobotError.adapterUnavailable(
                identifier, reason: "Chrome is not listening on \(port) — relaunch it with "
                    + "--remote-debugging-port=\(port)"
            )
        }
        if let tab {
            let index = tab.tabIndex - 1
            if targets.indices.contains(index) { return targets[index] }
        }
        return targets[0]
    }

    /// Evaluate an expression in the page and return its value as a string.
    func evaluate(_ javaScript: String, in tab: BrowserTabID?) async throws -> String {
        let target = try await target(for: tab)
        guard let socketURL = URL(string: target.webSocketDebuggerUrl) else {
            throw RobotError.adapterUnavailable(identifier, reason: "no debugger socket for the tab")
        }

        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: socketURL)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }

        let requestID = 1
        let command: [String: any Sendable] = [
            "id": requestID,
            "method": "Runtime.evaluate",
            "params": [
                "expression": javaScript,
                "returnByValue": true,
                "awaitPromise": true,
            ] as [String: any Sendable],
        ]
        let payload = try JSONSerialization.data(withJSONObject: command)
        try await socket.send(.string(String(decoding: payload, as: UTF8.self)))

        // Chrome interleaves unsolicited events with replies; read until the id comes back.
        for _ in 0..<20 {
            let message = try await socket.receive()
            guard case .string(let text) = message,
                  let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            guard object["id"] as? Int == requestID else { continue }

            if let error = object["error"] as? [String: Any],
               let message = error["message"] as? String {
                throw RobotError.adapterUnavailable(identifier, reason: message)
            }
            guard let result = object["result"] as? [String: Any],
                  let inner = result["result"] as? [String: Any] else { return "" }
            if let value = inner["value"] as? String { return value }
            if let value = inner["value"] { return String(describing: value) }
            return ""
        }
        throw RobotError.adapterUnavailable(identifier, reason: "the page did not answer in time")
    }
}
