import Darwin
import Foundation
import RobotDaemon
import RobotKit

/// `airobotd` — the always-on local robot runtime.
///
/// Normally started by launchd from the LaunchAgent inside AIRobot.app, which hands over an
/// already-bound socket. Started by hand it binds its own, which is the development path.
///
/// The process stays alive on the main run loop rather than on an async `main`: `NSWorkspace`
/// notifications — the cheap half of perception — are delivered through a run loop, and an async
/// main that simply awaits would never service them.

let arguments = Array(CommandLine.arguments.dropFirst())

func value(for flag: String) -> String? {
    guard let index = arguments.firstIndex(of: "--\(flag)"), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

func has(_ flag: String) -> Bool { arguments.contains("--\(flag)") }

if has("help") {
    print("""
    airobotd \(DaemonRuntime.version) — AIRobot local runtime

      --socket PATH     bind this path instead of using the launchd-activated socket
      --lock PATH       single-instance lock file
      --database PATH   skills and action-log database (default: the user's own)
      --team TEAMID     pin connecting clients to this Apple Team ID (production)
      --verbose         debug logging to stderr
      --no-observe      do not subscribe to system events at startup
      --history N       replayable state-event history depth (default 800)
      --approval-timeout S  seconds an approval prompt may go unanswered (default 30)
      --profile NAME    access profile: read-only | guarded | trusted (default guarded)
      --no-reasoning    never consult an external model, whatever credentials exist
      --reasoning-model NAME  model to ask for (default claude-opus-5)
      --reasoning-script P    answer from a JSON script instead of a model (testing)
      --profile-file P  read the access profile from a JSON file instead
      --help

    Without --team the daemon uses the development peer policy: same user, unsigned binaries
    accepted. That is required for `swift run` builds and must not be used for an installed
    daemon.
    """)
    exit(0)
}

var configuration = DaemonConfiguration(
    logLevel: has("verbose") ? .debug : .info,
    logToConsole: has("verbose"),
    pinnedTeamIdentifier: value(for: "team"),
    startEventObservation: !has("no-observe")
)
if let name = value(for: "profile") {
    guard let profile = AccessProfile.named(name) else {
        FileHandle.standardError.write(Data(
            "airobotd: unknown access profile \"\(name)\" — expected one of \(AccessProfile.presets.map(\.name).joined(separator: ", "))\n".utf8
        ))
        exit(2)
    }
    configuration.accessProfile = profile
}
if let path = value(for: "profile-file") {
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        // Decoded through `AccessProfile`'s own initializer, so a file cannot express a profile
        // that Swift code could not: the clamps apply either way.
        configuration.accessProfile = try JSONDecoder().decode(AccessProfile.self, from: data)
    } catch {
        FileHandle.standardError.write(Data("airobotd: could not read \(path): \(error)\n".utf8))
        exit(2)
    }
}
// Let the operator raise the ceiling the daemon will act under without a human approver.
// A reasoning client over MCP cannot answer an approval prompt, so anything above this level is
// refused rather than done. The app spawns the daemon at "medium" so the brain can click, type
// and drag — the everyday verbs — while genuinely destructive HIGH actions still stop dead.
if let level = value(for: "auto-approve") {
    let map: [String: RiskLevel] = ["low": .low, "medium": .medium, "high": .high]
    if let risk = map[level.lowercased()] {
        configuration.accessProfile.setAutoApproveUpTo(risk)
    }
}
configuration.reasoningEnabled = !has("no-reasoning")
if let model = value(for: "reasoning-model") { configuration.reasoningModel = model }
if let script = value(for: "reasoning-script") { configuration.reasoningScriptPath = script }
if let depth = value(for: "history").flatMap(Int.init) { configuration.stateHistoryLimit = depth }
if let seconds = value(for: "approval-timeout").flatMap(Int.init) {
    configuration.approvalTimeoutSeconds = max(1, seconds)
}
if let socket = value(for: "socket") { configuration.socketPath = socket }
if let lock = value(for: "lock") { configuration.lockPath = lock }
// A separate store, for a second instance or for a test that must not touch what this machine
// has learned.
if let database = value(for: "database") { configuration.databasePath = database }

let startup = Task {
    do {
        let runtime = try await DaemonRuntime.start(configuration)
        await runtime.waitUntilShutdown()
        exit(0)
    } catch let error as DaemonError {
        FileHandle.standardError.write(Data("airobotd: \(error.description)\n".utf8))
        // Another instance already holds the lock. Not a failure: launchd may legitimately race
        // two starts, and the one that loses should leave quietly.
        if case .alreadyRunning = error { exit(0) }
        exit(1)
    } catch {
        FileHandle.standardError.write(Data("airobotd: \(error)\n".utf8))
        exit(1)
    }
}

_ = startup
RunLoop.main.run()
