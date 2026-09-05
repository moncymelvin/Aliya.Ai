import AppKit
import Foundation
import RobotKit

/// A `Sendable` snapshot of one running process.
///
/// `NSRunningApplication` is a live, non-`Sendable` reference whose properties change underneath
/// you. Every value the robot cares about is copied out at read time so that nothing downstream
/// holds a handle that can mutate or that cannot cross an actor boundary.
public struct SystemApplicationInfo: Sendable, Hashable {
    public var processIdentifier: pid_t
    public var bundleIdentifier: String?
    public var localizedName: String
    public var bundlePath: String?
    public var isActive: Bool
    public var isHidden: Bool
    public var isTerminated: Bool
    public var isRegular: Bool
    public var launchDate: Date?

    public var applicationID: ApplicationID {
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            return ApplicationID(bundleIdentifier: bundleIdentifier)
        }
        return ApplicationID(processIdentifier: processIdentifier)
    }

    public func toNode(supportsAccessibility: Bool = true) -> ApplicationNode {
        let state: ApplicationNode.State
        if isTerminated {
            state = .terminated
        } else if isHidden {
            state = .hidden
        } else {
            state = .running
        }
        return ApplicationNode(
            id: applicationID,
            name: localizedName,
            bundleIdentifier: bundleIdentifier,
            processIdentifier: processIdentifier,
            bundlePath: bundlePath,
            state: state,
            isActive: isActive,
            isRegularApplication: isRegular,
            supportsAccessibility: supportsAccessibility,
            launchDate: launchDate,
            provenance: Provenance(source: .workspace)
        )
    }
}

/// Reads process-level facts from `NSWorkspace`.
///
/// Separated from the accessibility provider because this information needs no permission at
/// all: knowing which apps are running and which is frontmost works before the user has granted
/// anything, which is what lets the robot render a useful status screen on first launch.
public enum WorkspaceReader {

    /// Every running application, as inert values.
    ///
    /// `regularOnly` filters out the ~100 background agents and daemons a normal Mac runs.
    /// They have no windows and no UI, so including them would triple the state graph for no
    /// observable benefit.
    public static func runningApplications(regularOnly: Bool = true) -> [SystemApplicationInfo] {
        // Not `NSWorkspace.shared.runningApplications` directly: see `ApplicationRoster` for why
        // that array cannot be trusted to be current in a process without an event loop.
        ApplicationRoster.shared.applications().compactMap { app in
            let isRegular = app.activationPolicy == .regular
            guard !regularOnly || isRegular else { return nil }
            return SystemApplicationInfo(
                processIdentifier: app.processIdentifier,
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "pid \(app.processIdentifier)",
                bundlePath: app.bundleURL?.path,
                isActive: app.isActive,
                isHidden: app.isHidden,
                isTerminated: app.isTerminated,
                isRegular: isRegular,
                launchDate: app.launchDate
            )
        }
    }

    public static func frontmostApplication() -> SystemApplicationInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return SystemApplicationInfo(
            processIdentifier: app.processIdentifier,
            bundleIdentifier: app.bundleIdentifier,
            localizedName: app.localizedName ?? "pid \(app.processIdentifier)",
            bundlePath: app.bundleURL?.path,
            isActive: true,
            isHidden: app.isHidden,
            isTerminated: app.isTerminated,
            isRegular: app.activationPolicy == .regular,
            launchDate: app.launchDate
        )
    }

    public static func application(matching selector: ApplicationSelector) -> SystemApplicationInfo? {
        let all = runningApplications(regularOnly: false)
        switch selector {
        case .frontmost:
            return frontmostApplication()
        case .processIdentifier(let pid):
            return all.first { $0.processIdentifier == pid }
        case .bundleIdentifier(let bundle):
            return all.first { $0.bundleIdentifier == bundle }
        case .path(let path):
            let normalized = (path as NSString).standardizingPath
            return all.first { $0.bundlePath.map { ($0 as NSString).standardizingPath == normalized } ?? false }
        case .name(let name):
            if let exact = all.first(where: { $0.localizedName == name }) { return exact }
            let lowered = name.lowercased()
            return all.first { $0.localizedName.lowercased() == lowered }
                ?? all.first { $0.localizedName.lowercased().contains(lowered) }
        }
    }

    /// Locate an installed application bundle without launching it.
    ///
    /// Tries the bundle identifier first (`NSWorkspace` consults Launch Services, which finds
    /// apps wherever they are installed), then falls back to scanning the standard directories
    /// by display name.
    public static func locateApplicationBundle(for selector: ApplicationSelector) -> URL? {
        switch selector {
        case .bundleIdentifier(let bundle):
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
        case .path(let path):
            let url = URL(fileURLWithPath: path)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        case .name(let name):
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return url }
            let directories = [
                "/Applications",
                "/System/Applications",
                "/System/Applications/Utilities",
                "/Applications/Utilities",
                NSHomeDirectory() + "/Applications",
            ]
            let wanted = name.hasSuffix(".app") ? name : name + ".app"
            for directory in directories {
                let candidate = URL(fileURLWithPath: directory).appendingPathComponent(wanted)
                if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            }
            // Last resort: case-insensitive scan of /Applications.
            let lowered = wanted.lowercased()
            for directory in directories {
                guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { continue }
                if let hit = entries.first(where: { $0.lowercased() == lowered }) {
                    return URL(fileURLWithPath: directory).appendingPathComponent(hit)
                }
            }
            return nil
        case .processIdentifier(let pid):
            return runningApplications(regularOnly: false)
                .first { $0.processIdentifier == pid }?
                .bundlePath.map { URL(fileURLWithPath: $0) }
        case .frontmost:
            return frontmostApplication()?.bundlePath.map { URL(fileURLWithPath: $0) }
        }
    }
}
