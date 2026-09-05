import AppKit
import ApplicationServices
import Foundation
import RobotKit

/// Launching, focusing and quitting applications through native APIs.
///
/// The highest tier of the execution hierarchy, and a good illustration of why the hierarchy is
/// worth having: "open VS Code" is one Launch Services call that works whether or not the app is
/// running, whether or not it is visible, and whether or not the Dock is even available. The UI
/// equivalent — find the Dock, find the icon, click it — is slower, less reliable, and can fail
/// in ways that are invisible.
public struct ApplicationLauncher: Sendable {
    private let logger: RobotLogger

    public init(logger: RobotLogger = .disabled) {
        self.logger = logger
    }

    /// Launch an application, or activate it if it is already running.
    ///
    /// `activates = true` makes this idempotent: calling it on a running app focuses it rather
    /// than starting a second copy, which is exactly the semantics a task planner wants.
    @discardableResult
    public func launch(
        _ selector: ApplicationSelector,
        activate: Bool = true,
        arguments: [String] = []
    ) async throws -> SystemApplicationInfo {
        guard let bundleURL = WorkspaceReader.locateApplicationBundle(for: selector) else {
            throw RobotError.applicationNotFound(selector.description)
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activate
        configuration.addsToRecentItems = false
        if !arguments.isEmpty { configuration.arguments = arguments }

        do {
            let running = try await NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration)
            let info = SystemApplicationInfo(
                processIdentifier: running.processIdentifier,
                bundleIdentifier: running.bundleIdentifier,
                localizedName: running.localizedName ?? bundleURL.deletingPathExtension().lastPathComponent,
                bundlePath: running.bundleURL?.path,
                isActive: running.isActive,
                isHidden: running.isHidden,
                isTerminated: running.isTerminated,
                isRegular: running.activationPolicy == .regular,
                launchDate: running.launchDate
            )
            logger.info("launcher", "launched application", [
                "app": info.localizedName,
                "pid": "\(info.processIdentifier)",
                "path": bundleURL.path,
            ])
            return info
        } catch {
            throw RobotError.applicationLaunchFailed(
                selector.description,
                reason: error.localizedDescription
            )
        }
    }

    /// Bring an application to the front.
    ///
    /// Implemented as a launch with `activates: true` rather than
    /// `NSRunningApplication.activate`, which is deprecated in macOS 14 and, more importantly,
    /// silently fails when the caller is not itself frontmost. Launch Services has no such
    /// restriction.
    @discardableResult
    public func focus(_ selector: ApplicationSelector) async throws -> SystemApplicationInfo {
        guard let existing = WorkspaceReader.application(matching: selector) else {
            throw RobotError.applicationNotFound(selector.description)
        }
        // Two paths, chosen by what the process actually is, and the distinction is load-bearing.
        //
        // For a *bundled* application, `NSWorkspace.openApplication` on the .app is the way: a
        // process that is not itself in the foreground has no activation rights on macOS —
        // `NSRunningApplication.activate()` returns without doing anything from `airobotd`
        // (measured: Finder still frontmost 1.4s after the call) — and LaunchServices performs
        // the activation on the caller's behalf, at a cost of about 1.6 seconds.
        //
        // For a *bare executable* (no .app bundle — a dev tool, a test fixture), that same call
        // is a bug, and a visible one: LaunchServices "opens" a Unix executable the way Finder
        // would, by spawning a brand-new Terminal window that runs a second copy of it. Every
        // focus attempt left another Terminal window behind. The right tool there is the
        // accessibility API — setting `kAXFrontmostAttribute` on the application raises it, works
        // from a background process with the accessibility grant, and cannot launch anything.
        if let bundlePath = existing.bundlePath, bundlePath.hasSuffix(".app") {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.addsToRecentItems = false
            do {
                _ = try await NSWorkspace.shared.openApplication(
                    at: URL(fileURLWithPath: bundlePath),
                    configuration: configuration
                )
            } catch {
                throw RobotError.applicationLaunchFailed(selector.description, reason: error.localizedDescription)
            }
            logger.info("launcher", "focused application", ["app": existing.localizedName, "via": "open"])
            return existing
        }

        let element = AXUIElementCreateApplication(existing.processIdentifier)
        let status = AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        guard status == .success else {
            throw RobotError.applicationLaunchFailed(
                selector.description,
                reason: "not a bundled application, and accessibility would not raise it (AXError \(status.rawValue))"
            )
        }
        // Bounded confirmation: raising is asynchronous, and reporting success before the
        // application is actually in front would make the very next observation read the wrong
        // window.
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == existing.processIdentifier {
                break
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        logger.info("launcher", "focused application", ["app": existing.localizedName, "via": "ax-frontmost"])
        return existing
    }

    /// Open documents with a specific application, or with the system default.
    @discardableResult
    public func open(
        paths: [String],
        with selector: ApplicationSelector?,
        activate: Bool = true
    ) async throws -> String {
        let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        for url in urls where !FileManager.default.fileExists(atPath: url.path) {
            throw RobotError.invalidArgument("path does not exist: \(url.path)")
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activate
        configuration.addsToRecentItems = false

        if let selector {
            guard let bundleURL = WorkspaceReader.locateApplicationBundle(for: selector) else {
                throw RobotError.applicationNotFound(selector.description)
            }
            do {
                _ = try await NSWorkspace.shared.open(urls, withApplicationAt: bundleURL, configuration: configuration)
            } catch {
                throw RobotError.applicationLaunchFailed(selector.description, reason: error.localizedDescription)
            }
            logger.info("launcher", "opened paths", ["with": bundleURL.lastPathComponent, "count": "\(urls.count)"])
            return "opened \(urls.count) path(s) with \(bundleURL.lastPathComponent)"
        }

        for url in urls {
            guard NSWorkspace.shared.open(url) else {
                throw RobotError.applicationLaunchFailed(url.path, reason: "no default application")
            }
        }
        logger.info("launcher", "opened paths with default handler", ["count": "\(urls.count)"])
        return "opened \(urls.count) path(s) with the default application"
    }

    @discardableResult
    public func open(url string: String, with selector: ApplicationSelector?, activate: Bool = true) async throws -> String {
        guard let url = URL(string: string), url.scheme != nil else {
            throw RobotError.invalidArgument("not a valid URL: \(string)")
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activate

        if let selector {
            guard let bundleURL = WorkspaceReader.locateApplicationBundle(for: selector) else {
                throw RobotError.applicationNotFound(selector.description)
            }
            do {
                _ = try await NSWorkspace.shared.open([url], withApplicationAt: bundleURL, configuration: configuration)
            } catch {
                throw RobotError.applicationLaunchFailed(selector.description, reason: error.localizedDescription)
            }
            return "opened \(url.absoluteString) in \(bundleURL.lastPathComponent)"
        }

        guard NSWorkspace.shared.open(url) else {
            throw RobotError.applicationLaunchFailed(url.absoluteString, reason: "no handler for scheme \(url.scheme ?? "")")
        }
        return "opened \(url.absoluteString)"
    }

    /// Quit an application.
    ///
    /// `terminate` is the polite request — it lets the app run its normal shutdown, including
    /// prompting to save. `forceTerminate` sends SIGKILL and loses unsaved work, which is why
    /// the intent classifies it as HIGH risk.
    @discardableResult
    public func quit(_ selector: ApplicationSelector, force: Bool) async throws -> String {
        guard let info = WorkspaceReader.application(matching: selector) else {
            throw RobotError.applicationNotFound(selector.description)
        }
        guard let running = NSRunningApplication(processIdentifier: info.processIdentifier) else {
            throw RobotError.applicationNotFound("pid \(info.processIdentifier)")
        }

        let succeeded = force ? running.forceTerminate() : running.terminate()
        guard succeeded else {
            throw RobotError.actionFailed(
                element: info.localizedName,
                action: force ? "forceTerminate" : "terminate",
                reason: "the application refused to quit"
            )
        }
        logger.notice("launcher", "quit application", [
            "app": info.localizedName,
            "force": "\(force)",
        ])
        return "\(force ? "force-quit" : "quit") \(info.localizedName)"
    }

    @discardableResult
    public func hide(_ selector: ApplicationSelector) async throws -> String {
        guard let info = WorkspaceReader.application(matching: selector),
              let running = NSRunningApplication(processIdentifier: info.processIdentifier) else {
            throw RobotError.applicationNotFound(selector.description)
        }
        guard running.hide() else {
            throw RobotError.actionFailed(element: info.localizedName, action: "hide", reason: "hide returned false")
        }
        return "hid \(info.localizedName)"
    }
}
