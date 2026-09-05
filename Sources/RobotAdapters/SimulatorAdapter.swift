import Foundation
import RobotKit
import RobotMacOS

/// Drives the iOS Simulator through `simctl` rather than through its window.
///
/// Everything a person does to a simulator through the UI — choose a device, boot it, install a
/// build, launch it, read the log — `simctl` does deterministically, with an exit code, from a
/// command line. Clicking through the Simulator's menus to do the same thing would be slower and
/// would tell the robot nothing about whether it worked.
///
/// What `simctl` cannot do is *use* the app once it is running. That is where the rest of the
/// robot comes in: the Simulator forwards the simulated app's accessibility tree, so a button in
/// an iOS app is an ordinary `press` through the accessibility tier — and when an app draws its
/// own UI with no accessibility, the OCR and visual tiers apply exactly as they do anywhere else.
/// This adapter's job is to get to the point where those work.
public struct SimulatorAdapter: ApplicationAdapter {

    public let identifier = "simulator"
    public var supportedBundleIdentifiers: [String] { ["com.apple.iphonesimulator"] }

    private let runner: ProcessRunner
    private let logger: RobotLogger

    public init(runner: ProcessRunner = ProcessRunner(), logger: RobotLogger = .disabled) {
        self.runner = runner
        self.logger = logger
    }

    public func capabilities() -> AdapterCapabilities {
        AdapterCapabilities(
            canObserve: true,
            canRunProject: true,
            canBuildProject: false,
            canExecuteCommands: true,
            supportedIntents: [
                "listSimulators", "bootSimulator", "shutdownSimulator",
                "installApplication", "launchApplication", "terminateApplication",
            ],
            notes: "simctl-driven. Interaction with a running app goes through the ordinary "
                + "accessibility tier: the Simulator forwards the app's accessibility tree."
        )
    }

    public func isAvailable() async -> Bool {
        FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun")
    }

    // MARK: - Devices

    /// Every simulator this machine has, with its state.
    public func devices(availableOnly: Bool = true) async throws -> [SimulatorDevice] {
        var arguments = ["simctl", "list", "devices", "--json"]
        if availableOnly { arguments.append("available") }
        let result = try await runner.run(ShellCommand(
            executable: "/usr/bin/xcrun", arguments: arguments, timeout: 60
        ))
        guard result.succeeded, let devices = Self.parseDevices(result.standardOutput) else {
            throw RobotError.adapterUnavailable(identifier, reason: "simctl did not list devices")
        }
        return devices
    }

    /// The `simctl list devices --json` shape, separated from running it so it can be tested
    /// against a recorded sample rather than against whatever this machine happens to have.
    static func parseDevices(_ output: String) -> [SimulatorDevice]? {
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let byRuntime = json["devices"] as? [String: [[String: Any]]] else { return nil }

        var devices: [SimulatorDevice] = []
        for (runtimeKey, entries) in byRuntime {
            // `com.apple.CoreSimulator.SimRuntime.iOS-17-5` → `iOS 17.5`
            let runtime = runtimeKey
                .components(separatedBy: "SimRuntime.").last?
                .replacingOccurrences(of: "-", with: " ") ?? runtimeKey
            for entry in entries {
                guard let udid = entry["udid"] as? String else { continue }
                devices.append(SimulatorDevice(
                    udid: udid,
                    name: entry["name"] as? String ?? "",
                    runtime: prettyRuntime(runtime),
                    state: entry["state"] as? String ?? "Shutdown",
                    isAvailable: entry["isAvailable"] as? Bool ?? true
                ))
            }
        }
        // Booted first, then by name: the booted one is almost always the one meant.
        return devices.sorted {
            ($0.isBooted ? 0 : 1, $0.runtime, $0.name) < ($1.isBooted ? 0 : 1, $1.runtime, $1.name)
        }
    }

    /// `iOS 17 5` → `iOS 17.5`.
    static func prettyRuntime(_ raw: String) -> String {
        let parts = raw.split(separator: " ")
        guard parts.count >= 3 else { return raw }
        return "\(parts[0]) \(parts[1]).\(parts[2])"
    }

    /// The device a request means: the named one, else the booted one, else the newest iPhone.
    public func resolveDevice(_ name: String?) async throws -> SimulatorDevice {
        try Self.select(name, from: try await devices(), adapter: identifier)
    }

    static func select(
        _ name: String?, from all: [SimulatorDevice], adapter: String = "simulator"
    ) throws -> SimulatorDevice {
        if let name {
            if let exact = all.first(where: { $0.udid == name }) { return exact }
            if let match = all.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) {
                return match
            }
            throw RobotError.applicationNotFound("no simulator matching \"\(name)\"")
        }
        if let booted = all.first(where: \.isBooted) { return booted }
        guard let device = all.first(where: { $0.name.contains("iPhone") }) ?? all.first else {
            throw RobotError.adapterUnavailable(adapter, reason: "no simulators are available")
        }
        return device
    }

    public func boot(_ device: SimulatorDevice) async throws {
        guard !device.isBooted else { return }
        _ = try await simctl(["boot", device.udid], timeout: 300)
        // Bring the Simulator window up: a booted device with no window is invisible to the rest
        // of the robot, which reads windows.
        _ = try? await runner.run(ShellCommand(
            executable: "/usr/bin/open", arguments: ["-a", "Simulator"], timeout: 60
        ))
        try await waitForState("Booted", device: device, timeout: 180)
    }

    public func shutdown(_ device: SimulatorDevice) async throws {
        guard device.isBooted else { return }
        _ = try await simctl(["shutdown", device.udid], timeout: 120)
    }

    /// Wait until a device reaches a state, rather than assuming it did.
    private func waitForState(_ state: String, device: SimulatorDevice, timeout: Double) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let current = try? await devices().first(where: { $0.udid == device.udid }),
               current.state == state {
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw RobotError.timeout(waitingFor: "simulator \(device.name) to be \(state)", seconds: timeout)
    }

    // MARK: - Applications

    public func install(_ appPath: String, on device: SimulatorDevice) async throws {
        let expanded = NSString(string: appPath).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else {
            throw RobotError.invalidArgument("no app bundle at \(expanded)")
        }
        _ = try await simctl(["install", device.udid, expanded], timeout: 300)
    }

    public func uninstall(_ bundleIdentifier: String, on device: SimulatorDevice) async throws {
        _ = try await simctl(["uninstall", device.udid, bundleIdentifier], timeout: 120)
    }

    /// Launch an installed application, allowing for the install not having settled yet.
    ///
    /// `simctl install` returns before the simulator has finished registering the bundle, and a
    /// `launch` in that window fails with "An error was encountered processing the command"
    /// rather than with anything specific. It is intermittent — the same sequence succeeds by
    /// hand a second later — which is exactly the shape of failure that is worth one short retry
    /// and not worth reporting as "your app is broken".
    @discardableResult
    public func launch(_ bundleIdentifier: String, on device: SimulatorDevice) async throws -> String {
        var lastError: (any Error)?
        for attempt in 1...3 {
            do {
                return try await simctl(["launch", device.udid, bundleIdentifier], timeout: 120)
            } catch {
                lastError = error
                logger.debug("simulator", "launch failed; the install may not have settled", [
                    "attempt": "\(attempt)",
                    "bundle": bundleIdentifier,
                ])
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
        }
        throw lastError ?? RobotError.adapterUnavailable(identifier, reason: "launch failed")
    }

    public func terminate(_ bundleIdentifier: String, on device: SimulatorDevice) async throws {
        _ = try await simctl(["terminate", device.udid, bundleIdentifier], timeout: 60)
    }

    /// Applications installed on a device.
    public func installedApplications(on device: SimulatorDevice) async throws -> [SimulatorApplication] {
        let output = try await simctl(["listapps", device.udid], timeout: 120)
        // `listapps` emits an old-style property list, not JSON. Converted rather than parsed by
        // hand: `plutil` is on every Mac and gets the edge cases right.
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("airobot-listapps-\(UUID().uuidString.prefix(8)).plist")
        try output.write(to: temporary, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: temporary) }

        let converted = try await runner.run(ShellCommand(
            executable: "/usr/bin/plutil",
            arguments: ["-convert", "json", "-o", "-", temporary.path],
            timeout: 60
        ))
        guard converted.succeeded else { return [] }
        return Self.parseApplications(converted.standardOutput)
    }

    /// The JSON `plutil` produces from `listapps`, separated so it can be tested directly.
    static func parseApplications(_ output: String) -> [SimulatorApplication] {
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        return json.compactMap { key, value in
            guard let entry = value as? [String: Any] else { return nil }
            // User applications only: a simulator has a hundred Apple bundles nobody means.
            guard (entry["ApplicationType"] as? String) == "User" else { return nil }
            return SimulatorApplication(
                bundleIdentifier: key,
                name: entry["CFBundleDisplayName"] as? String
                    ?? entry["CFBundleName"] as? String ?? key,
                path: entry["Path"] as? String
            )
        }.sorted { $0.name < $1.name }
    }

    /// Recent log output from a device, bounded.
    public func log(on device: SimulatorDevice, lastSeconds: Int = 60, predicate: String? = nil) async throws -> String {
        var arguments = ["simctl", "spawn", device.udid, "log", "show",
                         "--last", "\(lastSeconds)s", "--style", "compact"]
        if let predicate {
            arguments.append(contentsOf: ["--predicate", predicate])
        }
        let result = try await runner.run(ShellCommand(
            executable: "/usr/bin/xcrun", arguments: arguments, timeout: 120
        ))
        // Untrusted like any other captured output: it is redacted before anyone sees it.
        return SecretRegistry.redact(String(result.standardOutput.suffix(20000)))
    }

    // MARK: - Running simctl

    @discardableResult
    private func simctl(_ arguments: [String], timeout: TimeInterval) async throws -> String {
        let result = try await runner.run(ShellCommand(
            executable: "/usr/bin/xcrun", arguments: ["simctl"] + arguments, timeout: timeout
        ))
        guard result.succeeded else {
            throw RobotError.processFailed(
                command: result.command,
                exitCode: result.exitCode,
                stderr: String((result.standardError.isEmpty ? result.standardOutput : result.standardError).suffix(1000))
            )
        }
        return result.standardOutput
    }

    // MARK: - Intents

    public func bid(for intent: RobotIntent, context: ActionContext) async -> ExecutorBid? {
        guard case .simulator(let action) = intent else { return nil }
        guard await isAvailable() else { return nil }
        return ExecutorBid(
            confidence: 1.0,
            detail: "simctl: \(action.describedText)",
            resolvedTarget: action.describedTarget,
            riskAdjustment: action.riskLevel
        )
    }

    public func execute(_ intent: RobotIntent, context: ActionContext) async throws -> ActionOutcome {
        guard case .simulator(let action) = intent else {
            throw RobotError.noExecutorAvailable(intent: intent.describedText)
        }
        try await context.control.checkpoint()

        switch action {
        case .list:
            let devices = try await devices()
            return ActionOutcome(
                detail: "\(devices.count) simulator(s)",
                output: .text(devices.map(\.describedText).joined(separator: "\n"))
            )

        case .boot(let name):
            let device = try await resolveDevice(name)
            try await boot(device)
            return ActionOutcome(detail: "booted \(device.describedText)")

        case .shutdown(let name):
            let device = try await resolveDevice(name)
            try await shutdown(device)
            return ActionOutcome(detail: "shut down \(device.name)")

        case .install(let path, let name):
            let device = try await resolveDevice(name)
            try await install(path, on: device)
            return ActionOutcome(detail: "installed \((path as NSString).lastPathComponent) on \(device.name)")

        case .uninstall(let bundle, let name):
            let device = try await resolveDevice(name)
            try await uninstall(bundle, on: device)
            return ActionOutcome(detail: "uninstalled \(bundle) from \(device.name)")

        case .launch(let bundle, let name):
            let device = try await resolveDevice(name)
            let output = try await launch(bundle, on: device)
            return ActionOutcome(
                detail: "launched \(bundle) on \(device.name)",
                output: .text(output.trimmingCharacters(in: .whitespacesAndNewlines))
            )

        case .terminate(let bundle, let name):
            let device = try await resolveDevice(name)
            try await terminate(bundle, on: device)
            return ActionOutcome(detail: "terminated \(bundle) on \(device.name)")
        }
    }
}
