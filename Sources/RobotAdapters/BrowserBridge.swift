import Foundation
import RobotKit
import RobotMacOS

/// A way to talk to a browser.
///
/// A protocol with one implementation today and room for a second. The one that exists drives the
/// browser's own scripting interface; the one that does not yet is a WebSocket to an extension.
/// Keeping the seam here means the adapter above it — and everything above that — does not change
/// when the second arrives.
public protocol BrowserBridge: Sendable {
    var identifier: String { get }
    /// The browser this bridge drives.
    var bundleIdentifier: String { get }

    /// How much is reachable right now.
    func accessLevel() async -> BrowserAccessLevel
    /// What the user would have to do to reach the next level, if anything.
    func upgradeAdvice() -> String?

    func tabs() async throws -> [BrowserTab]
    func activate(_ tab: BrowserTabID) async throws
    func navigate(_ tab: BrowserTabID?, to url: String) async throws
    func openTab(url: String) async throws -> BrowserTabID
    func closeTab(_ tab: BrowserTabID) async throws

    /// Read the page: its elements, its text, its readiness.
    func page(_ tab: BrowserTabID?) async throws -> BrowserPageState
    /// Click an element the page script found.
    func click(selector: String, in tab: BrowserTabID?) async throws
    /// Put text into a form control.
    func fill(selector: String, text: String, in tab: BrowserTabID?) async throws
    /// Submit the form containing an element.
    func submit(selector: String, in tab: BrowserTabID?) async throws
}

/// Drives a browser through its own AppleScript interface.
///
/// ## Why this rather than a socket
///
/// The obvious design is a local WebSocket server and a browser extension. This is better on
/// every axis that matters here: it opens **no listening socket at all**, so there is nothing to
/// authenticate, nothing to firewall, and no port for another process on the machine to find. It
/// needs no extension installed, so there is no second piece of software to keep in step with the
/// robot. And it is bounded by the browser's own permission model rather than by ours.
///
/// The cost is honest and worth stating: page access needs a permission the user grants once, by
/// hand, from a menu. Until they do, the robot can list tabs, read their URLs and navigate them,
/// but cannot touch a page — and it says so, with the exact menu path, rather than failing in a
/// way that looks like a bug.
///
/// ## What is sent to the browser
///
/// A fixed script. A caller supplies a *selector* or a *phrase*, never code: every caller-supplied
/// string is JSON-encoded into a literal before it reaches the page. Anything else would be
/// arbitrary JavaScript execution with a nicer name, and the page's own content — which is
/// untrusted — would be able to reach it.
public struct AppleScriptBrowserBridge: BrowserBridge {

    public let identifier: String
    public let bundleIdentifier: String
    /// What AppleScript calls this application.
    private let applicationName: String
    private let runner: ProcessRunner
    private let logger: RobotLogger

    public init(
        applicationName: String,
        bundleIdentifier: String,
        runner: ProcessRunner = ProcessRunner(),
        logger: RobotLogger = .disabled
    ) {
        self.identifier = "browser:\(applicationName.lowercased().replacingOccurrences(of: " ", with: "-"))"
        self.applicationName = applicationName
        self.bundleIdentifier = bundleIdentifier
        self.runner = runner
        self.logger = logger
    }

    /// The browsers this build knows how to drive.
    ///
    /// All Chromium-derived browsers share Chrome's scripting vocabulary, which is why one
    /// implementation covers them. Safari's differs and is handled by the same type through
    /// `isSafari`.
    public static func known(
        runner: ProcessRunner = ProcessRunner(),
        logger: RobotLogger = .disabled
    ) -> [AppleScriptBrowserBridge] {
        [
            ("Google Chrome", "com.google.Chrome"),
            ("Brave Browser", "com.brave.Browser"),
            ("Microsoft Edge", "com.microsoft.edgemac"),
            ("Arc", "company.thebrowser.Browser"),
            ("Safari", "com.apple.Safari"),
        ].map {
            AppleScriptBrowserBridge(
                applicationName: $0.0, bundleIdentifier: $0.1, runner: runner, logger: logger
            )
        }
    }

    private var isSafari: Bool { bundleIdentifier == "com.apple.Safari" }

    // MARK: - Availability

    /// What this browser will let the robot do.
    ///
    /// Answering it means talking to the browser twice — list the tabs, then try to evaluate a
    /// trivial expression — because the permission is a per-application setting with no API to
    /// query. That costs the better part of a second, and the engine asks every executor to bid
    /// on every action, so the answer is cached: a permission a person granted in System
    /// Settings does not change between two keystrokes, and re-proving it before every click made
    /// pressing a button in an unrelated application take 1.7 seconds.
    public func accessLevel() async -> BrowserAccessLevel {
        if let cached = await Self.cache.value(for: bundleIdentifier) { return cached }

        let level: BrowserAccessLevel
        if WorkspaceReader.application(matching: .bundleIdentifier(bundleIdentifier)) == nil {
            level = .none
        } else if (try? await tabs()) == nil {
            level = .none
        } else if (try? await evaluate("1", in: nil)) == nil {
            level = .navigation
        } else {
            level = .document
        }
        await Self.cache.store(level, for: bundleIdentifier)
        return level
    }

    /// Short-lived, and short on purpose: long enough to cover a burst of bids, short enough that
    /// granting the permission takes effect while the robot is still running.
    private actor AccessLevelCache {
        private var entries: [String: (level: BrowserAccessLevel, at: ContinuousClock.Instant)] = [:]
        private let lifetime: Duration = .seconds(20)

        func value(for bundleIdentifier: String) -> BrowserAccessLevel? {
            guard let entry = entries[bundleIdentifier],
                  entry.at.duration(to: .now) < lifetime else { return nil }
            return entry.level
        }

        func store(_ level: BrowserAccessLevel, for bundleIdentifier: String) {
            entries[bundleIdentifier] = (level, .now)
        }
    }

    private static let cache = AccessLevelCache()

    public func upgradeAdvice() -> String? {
        isSafari
            ? "Safari: enable Develop > Developer Settings > \"Allow JavaScript from Apple Events\""
            : "\(applicationName): enable View > Developer > \"Allow JavaScript from Apple Events\""
    }

    // MARK: - Tabs

    public func tabs() async throws -> [BrowserTab] {
        // Field-separated rather than JSON: AppleScript's text handling makes building JSON in
        // the script itself far more fragile than joining with a delimiter no URL contains.
        let script = isSafari
            ? """
            set out to ""
            tell application "Safari"
                set w to 0
                repeat with win in windows
                    set w to w + 1
                    set t to 0
                    repeat with tb in tabs of win
                        set t to t + 1
                        set active to 0
                        try
                            if (index of tb) is (index of current tab of win) then set active to 1
                        end try
                        set out to out & w & "\\t" & t & "\\t" & active & "\\t" & (URL of tb) & "\\t" & (name of tb) & "\\n"
                    end repeat
                end repeat
            end tell
            return out
            """
            : """
            set out to ""
            tell application "\(applicationName)"
                set w to 0
                repeat with win in windows
                    set w to w + 1
                    set t to 0
                    set activeIndex to active tab index of win
                    repeat with tb in tabs of win
                        set t to t + 1
                        set active to 0
                        if t is activeIndex then set active to 1
                        set out to out & w & "\\t" & t & "\\t" & active & "\\t" & (URL of tb) & "\\t" & (title of tb) & "\\n"
                    end repeat
                end repeat
            end tell
            return out
            """

        let output = try await run(script)
        return output.split(separator: "\n").compactMap { line in
            let fields = line.components(separatedBy: "\t")
            guard fields.count >= 5,
                  let window = Int(fields[0]), let tab = Int(fields[1]) else { return nil }
            return BrowserTab(
                id: BrowserTabID(windowIndex: window, tabIndex: tab),
                title: fields[4...].joined(separator: "\t"),
                url: fields[3],
                isActive: fields[2] == "1"
            )
        }
    }

    public func activate(_ tab: BrowserTabID) async throws {
        let script = isSafari
            ? """
            tell application "Safari"
                set current tab of window \(tab.windowIndex) to tab \(tab.tabIndex) of window \(tab.windowIndex)
                set index of window \(tab.windowIndex) to 1
                activate
            end tell
            """
            : """
            tell application "\(applicationName)"
                set active tab index of window \(tab.windowIndex) to \(tab.tabIndex)
                set index of window \(tab.windowIndex) to 1
                activate
            end tell
            """
        _ = try await run(script)
    }

    public func navigate(_ tab: BrowserTabID?, to url: String) async throws {
        let literal = Self.appleScriptString(url)
        let target = tab.map { isSafari
            ? "tab \($0.tabIndex) of window \($0.windowIndex)"
            : "tab \($0.tabIndex) of window \($0.windowIndex)"
        } ?? (isSafari ? "front document" : "active tab of front window")

        let script = """
        tell application "\(applicationName)"
            set URL of \(target) to \(literal)
        end tell
        """
        _ = try await run(script)
    }

    public func openTab(url: String) async throws -> BrowserTabID {
        let literal = Self.appleScriptString(url)
        let script = isSafari
            ? """
            tell application "Safari"
                if (count of windows) is 0 then make new document
                tell front window
                    set newTab to make new tab with properties {URL:\(literal)}
                    set current tab to newTab
                end tell
                activate
            end tell
            """
            : """
            tell application "\(applicationName)"
                if (count of windows) is 0 then make new window
                tell front window
                    make new tab with properties {URL:\(literal)}
                end tell
                activate
            end tell
            """
        _ = try await run(script)

        // The tab list is authoritative; the script's own answer is not, because a browser may
        // reuse an existing tab or open the URL in a different window.
        let all = try await tabs()
        return all.first { $0.isActive }?.id ?? all.last?.id
            ?? BrowserTabID(windowIndex: 1, tabIndex: 1)
    }

    public func closeTab(_ tab: BrowserTabID) async throws {
        let script = """
        tell application "\(applicationName)"
            close tab \(tab.tabIndex) of window \(tab.windowIndex)
        end tell
        """
        _ = try await run(script)
    }

    // MARK: - The page

    public func page(_ tab: BrowserTabID?) async throws -> BrowserPageState {
        let raw = try await evaluate(Self.pageScript, in: tab)
        guard let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(PageScriptResult.self, from: data) else {
            throw RobotError.adapterUnavailable(
                identifier, reason: "the page did not answer with readable state"
            )
        }
        var resolved = tab
        if resolved == nil {
            resolved = try await tabs().first { $0.isActive }?.id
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
        _ = try await evaluate(Self.actionScript(kind: "click", selector: selector), in: tab)
    }

    public func fill(selector: String, text: String, in tab: BrowserTabID?) async throws {
        _ = try await evaluate(
            Self.actionScript(kind: "fill", selector: selector, text: text), in: tab
        )
    }

    public func submit(selector: String, in tab: BrowserTabID?) async throws {
        _ = try await evaluate(Self.actionScript(kind: "submit", selector: selector), in: tab)
    }

    // MARK: - Running things

    /// Evaluate JavaScript in a tab, and get its result back as a string.
    private func evaluate(_ javascript: String, in tab: BrowserTabID?) async throws -> String {
        let literal = Self.appleScriptString(javascript)
        let script: String
        if isSafari {
            let target = tab.map { "tab \($0.tabIndex) of window \($0.windowIndex)" } ?? "front document"
            script = """
            tell application "Safari"
                do JavaScript \(literal) in \(target)
            end tell
            """
        } else {
            let target = tab.map { "tab \($0.tabIndex) of window \($0.windowIndex)" }
                ?? "active tab of front window"
            script = """
            tell application "\(applicationName)"
                execute \(target) javascript \(literal)
            end tell
            """
        }
        return try await run(script)
    }

    private func run(_ script: String) async throws -> String {
        let result = try await runner.run(ShellCommand(
            executable: "/usr/bin/osascript", arguments: ["-e", script], timeout: 20
        ))
        guard result.succeeded else {
            let message = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
            if message.contains("Executing JavaScript through AppleScript is turned off")
                || message.contains("not allowed to send Apple events")
                || message.contains("Allow JavaScript") {
                throw RobotError.adapterUnavailable(
                    identifier,
                    reason: upgradeAdvice() ?? "the browser refused the request"
                )
            }
            throw RobotError.adapterUnavailable(identifier, reason: message.isEmpty ? "osascript failed" : message)
        }
        return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Quote a Swift string as an AppleScript string literal.
    ///
    /// The only place caller-supplied text crosses into a script, so it is the only place an
    /// injection could happen. Backslashes first, then quotes, then the line breaks AppleScript
    /// will not accept inside a literal.
    static func appleScriptString(_ value: String) -> String {
        var escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "\"", with: "\\\"")
        escaped = escaped.replacingOccurrences(of: "\n", with: "\\n")
        escaped = escaped.replacingOccurrences(of: "\r", with: "\\r")
        escaped = escaped.replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    // MARK: - The page script

    struct PageScriptResult: Decodable {
        var url: String = ""
        var title: String = ""
        var readyState: String = ""
        var text: String = ""
        var elements: [RawElement] = []

        struct RawElement: Decodable {
            var selector: String = ""
            var tag: String = ""
            var role: String = ""
            var href: String = ""
            var text: String = ""
            var value: String?
            var placeholder: String?
            var x: Double = 0
            var y: Double = 0
            var width: Double = 0
            var height: Double = 0
            var visible: Bool = true
            var enabled: Bool = true

            var asElement: DOMElement {
                DOMElement(
                    selector: selector, tag: tag, role: role, text: text,
                    value: value, placeholder: placeholder,
                    frame: RobotRect(x: x, y: y, width: width, height: height),
                    isVisible: visible, isEnabled: enabled,
                    attributes: href.isEmpty ? [:] : ["href": href]
                )
            }
        }
    }

    /// Reads the page. Fixed — no caller-supplied fragment reaches it.
    ///
    /// Collects only what the robot can act on or read: interactive elements and headings, with a
    /// selector precise enough to find each again. It deliberately does not walk the whole DOM: a
    /// real page has tens of thousands of nodes, almost none of which anybody would click.
    static let pageScript = """
    (function () {
      function selectorFor(el) {
        if (el.id) return '#' + CSS.escape(el.id);
        var parts = [];
        var node = el;
        while (node && node.nodeType === 1 && parts.length < 6) {
          var part = node.nodeName.toLowerCase();
          if (node.parentNode) {
            var siblings = Array.prototype.filter.call(
              node.parentNode.children, function (c) { return c.nodeName === node.nodeName; }
            );
            if (siblings.length > 1) part += ':nth-of-type(' + (siblings.indexOf(node) + 1) + ')';
          }
          parts.unshift(part);
          node = node.parentElement;
        }
        return parts.join(' > ');
      }
      function label(el) {
        var aria = el.getAttribute('aria-label');
        if (aria) return aria.trim();
        if (el.id) {
          var forLabel = document.querySelector('label[for="' + CSS.escape(el.id) + '"]');
          if (forLabel && forLabel.innerText) return forLabel.innerText.trim();
        }
        if (el.tagName === 'INPUT' && (el.type === 'submit' || el.type === 'button')) {
          return (el.value || '').trim();
        }
        var text = (el.innerText || el.textContent || '').trim();
        if (text) return text.slice(0, 200);
        return (el.getAttribute('title') || el.getAttribute('alt') || '').trim();
      }
      var wanted = 'a[href],button,input,select,textarea,[role=button],[role=link],[role=tab],'
        + '[role=menuitem],[role=checkbox],[role=radio],[onclick],summary,h1,h2,h3';
      var out = [];
      var seen = new Set();
      var nodes = document.querySelectorAll(wanted);
      for (var i = 0; i < nodes.length && out.length < 400; i++) {
        var el = nodes[i];
        if (seen.has(el)) continue;
        seen.add(el);
        var r = el.getBoundingClientRect();
        var style = window.getComputedStyle(el);
        var visible = r.width > 0 && r.height > 0
          && style.visibility !== 'hidden' && style.display !== 'none'
          && parseFloat(style.opacity || '1') > 0.05;
        out.push({
          selector: selectorFor(el),
          tag: el.tagName.toLowerCase(),
          role: el.getAttribute('role') || '',
          href: (el.tagName === 'A' ? (el.href || '') : ''),
          text: label(el),
          value: (el.value !== undefined && el.value !== null) ? String(el.value).slice(0, 200) : null,
          placeholder: el.getAttribute('placeholder'),
          x: r.left, y: r.top, width: r.width, height: r.height,
          visible: visible,
          enabled: !el.disabled && el.getAttribute('aria-disabled') !== 'true'
        });
      }
      return JSON.stringify({
        url: location.href,
        title: document.title,
        readyState: document.readyState,
        text: (document.body ? (document.body.innerText || '') : '').slice(0, 8000),
        elements: out
      });
    })()
    """

    /// Acts on one element. The selector and any text are JSON literals, never code.
    static func actionScript(kind: String, selector: String, text: String? = nil) -> String {
        let selectorLiteral = jsonString(selector)
        let textLiteral = text.map(jsonString) ?? "null"
        return """
        (function () {
          var el = document.querySelector(\(selectorLiteral));
          if (!el) return 'not-found';
          var text = \(textLiteral);
          if (\(jsonString(kind)) === 'click') {
            el.scrollIntoView({block: 'center'});
            el.click();
            return 'ok';
          }
          if (\(jsonString(kind)) === 'fill') {
            el.scrollIntoView({block: 'center'});
            el.focus();
            var setter = Object.getOwnPropertyDescriptor(el.constructor.prototype, 'value');
            if (setter && setter.set) { setter.set.call(el, text); } else { el.value = text; }
            el.dispatchEvent(new Event('input', {bubbles: true}));
            el.dispatchEvent(new Event('change', {bubbles: true}));
            return 'ok';
          }
          if (\(jsonString(kind)) === 'submit') {
            var form = el.form || el.closest('form');
            if (!form) { el.click(); return 'ok'; }
            if (typeof form.requestSubmit === 'function') { form.requestSubmit(); } else { form.submit(); }
            return 'ok';
          }
          return 'unknown';
        })()
        """
    }

    /// A JavaScript string literal.
    ///
    /// Written out rather than delegated to `JSONEncoder`, which refuses a bare string unless it
    /// is told fragments are allowed — and which, when it refuses, would leave this returning an
    /// empty literal and every selector silently wrong. This is the boundary that stops a
    /// caller-supplied selector from becoming code, so it does not get to fail quietly.
    ///
    /// Line separators are escaped as well as the obvious characters: U+2028 and U+2029 are
    /// legal inside a JSON string and terminate a line inside a JavaScript one.
    static func jsonString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
