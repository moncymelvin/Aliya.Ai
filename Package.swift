// swift-tools-version: 6.0
import PackageDescription

/// AIRobot — a local-first macOS computer-control runtime.
///
/// Module boundaries are enforced by the package graph, not by convention:
///
///   RobotKit         pure domain core. No AppKit, no ApplicationServices, no networking.
///                    Everything here is unit-testable without any TCC permission.
///   RobotMacOS       the only module allowed to touch macOS system APIs
///                    (Accessibility, NSWorkspace, CGEvent, Process, TCC).
///   RobotAdapters    application-specific knowledge (shell, editors, Xcode).
///   RobotSkills      persisted, reusable workflows (SQLite).
///   RobotReasoning   external LLM providers. NOTHING else in the graph may import this
///                    module except RobotEngine, which holds it behind a protocol.
///   RobotEngine      composition root: wires perception + action + adapters + skills.
///   airobot          headless CLI (second process, same engine).
///   AIRobotApp       SwiftUI debug/control surface.
///
/// Note the direction of the arrows: RobotKit imports nothing. That is the whole point —
/// the robot's domain model cannot accidentally grow a dependency on a vendor's API.
let package = Package(
    name: "AIRobot",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RobotEngine", targets: ["RobotEngine"]),
        .library(name: "RobotIPC", targets: ["RobotIPC"]),
        .library(name: "RobotClient", targets: ["RobotClient"]),
        .executable(name: "airobot", targets: ["airobot"]),
        .executable(name: "airobotd", targets: ["airobotd"]),
        .executable(name: "AIRobotApp", targets: ["AIRobotApp"]),
        .executable(name: "airobot-mcp", targets: ["airobot-mcp"]),
        .library(name: "RobotMCP", targets: ["RobotMCP"]),
        .library(name: "RobotVoice", targets: ["RobotVoice"]),
    ],
    targets: [
        .target(name: "RobotKit", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "RobotMacOS", dependencies: ["RobotKit"], swiftSettings: [.swiftLanguageMode(.v6)]),
        // The wire protocol. Depends on RobotKit and nothing else — not on RobotMacOS, not on
        // RobotEngine — so the same protocol can be spoken by the daemon, the CLI, the app, and
        // later by a browser or editor bridge over a different transport.
        .target(name: "RobotIPC", dependencies: ["RobotKit"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "RobotAdapters", dependencies: ["RobotKit", "RobotMacOS"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "RobotSkills", dependencies: ["RobotKit"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "RobotReasoning", dependencies: ["RobotKit"], swiftSettings: [.swiftLanguageMode(.v6)]),
        // Frame-rate perception: capture, deterministic local analysis, tracking, metrics.
        // Its own module because it has a different shape from everything else — a loop with a
        // millisecond budget rather than a request answered on demand — and because the rule
        // that no external model may run inside that loop is easier to keep when the loop cannot
        // reach one: this target does not depend on RobotReasoning and never will.
        .target(
            name: "RobotRealtime",
            dependencies: ["RobotKit", "RobotMacOS"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "RobotEngine",
            // RobotIPC for the wire payload types the engine converts its own results into.
            // RobotIPC depends only on RobotKit, so this stays acyclic.
            dependencies: [
                "RobotKit", "RobotMacOS", "RobotAdapters", "RobotSkills", "RobotReasoning",
                "RobotIPC", "RobotRealtime",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // The daemon's logic lives in a library, not in the executable target, so the socket and
        // peer-identity boundary can be integration-tested against a real socket. An executable
        // target with `@main` cannot be imported by a test target.
        .target(
            name: "RobotDaemon",
            dependencies: ["RobotKit", "RobotMacOS", "RobotIPC", "RobotEngine", "RobotReasoning"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(name: "airobotd", dependencies: ["RobotDaemon"], swiftSettings: [.swiftLanguageMode(.v6)]),
        // The client side of the protocol, plus the abstraction that makes an in-process robot
        // and a remote one interchangeable to a caller.
        .target(
            name: "RobotClient",
            dependencies: ["RobotKit", "RobotIPC", "RobotEngine"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // The MCP adapter. Deliberately does NOT depend on RobotMacOS or RobotEngine: it is a
        // thin translation from MCP to RobotClient, and cannot reach AX/CGEvent/PTY/capture code
        // because it does not link the module that holds them.
        // Voice input, as an abstraction. Depends on nothing else in the robot: mic → text is a
        // self-contained concern, and coupling it to Claude or to the engine is exactly what the
        // design forbids.
        .target(name: "RobotVoice", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(
            name: "RobotMCP",
            dependencies: ["RobotKit", "RobotIPC", "RobotClient"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(name: "airobot-mcp", dependencies: ["RobotMCP", "RobotClient"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(
            name: "airobot",
            dependencies: ["RobotEngine", "RobotClient", "RobotRealtime"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "AIRobotApp",
            dependencies: ["RobotEngine", "RobotSkills", "RobotIPC", "RobotVoice"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        .testTarget(name: "RobotKitTests", dependencies: ["RobotKit"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "RobotSkillsTests", dependencies: ["RobotSkills", "RobotKit"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(
            name: "RobotEngineTests",
            dependencies: ["RobotEngine", "RobotReasoning"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(name: "RobotIPCTests", dependencies: ["RobotIPC", "RobotKit"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "RobotMCPTests", dependencies: ["RobotMCP", "RobotKit", "RobotIPC"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "RobotVoiceTests", dependencies: ["RobotVoice"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(
            name: "RobotDaemonTests",
            dependencies: ["RobotDaemon", "RobotIPC", "RobotKit", "RobotMacOS"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(name: "RobotMacOSTests", dependencies: ["RobotMacOS", "RobotKit"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(
            name: "RobotAdaptersTests",
            dependencies: ["RobotAdapters", "RobotKit", "RobotMacOS"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "RobotRealtimeTests",
            dependencies: ["RobotRealtime", "RobotKit", "RobotMacOS"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "RobotClientTests",
            dependencies: ["RobotClient", "RobotDaemon", "RobotIPC", "RobotKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
