import Foundation
import RobotClient
import RobotKit
import RobotMCP

/// `airobot-mcp` — the Model Context Protocol server Claude Desktop launches to reach AIRobot.
///
/// Claude Desktop spawns this process and speaks JSON-RPC over its stdin/stdout. It connects to
/// the already-running `airobotd`, exactly like the CLI does, and never runs an embedded robot:
/// a task must outlive this process (the daemon owns it), and an in-process robot inside a
/// Claude-launched child would attribute the Mac's privacy grants to Claude Desktop, which is the
/// one thing this architecture exists to avoid.

let arguments = Array(CommandLine.arguments.dropFirst())

func has(_ flag: String) -> Bool { arguments.contains("--\(flag)") }
func value(for flag: String) -> String? {
    guard let index = arguments.firstIndex(of: "--\(flag)"), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

if has("help") {
    FileHandle.standardError.write(Data("""
    airobot-mcp — AIRobot's MCP server for Claude Desktop

      --allow-screenshots   offer the screenshot tool (off by default: a pixel image is the one
                            read redaction cannot clean)
      --socket PATH         daemon socket (default: the standard location)
      --verbose             debug logging to stderr
      --help

    Claude Desktop launches this over stdio. It connects to a running airobotd; start one with
    `airobotd` if none is running.

    """.utf8))
    exit(0)
}

// stderr only — stdout is the protocol channel.
// stderr sink — stdout is the protocol channel, and a stray log line there corrupts the stream.
let logger = RobotLogger(
    minimumLevel: has("verbose") ? .debug : .warning,
    sinks: [ConsoleLogSink(useStderr: true)]
)

let options = RobotSessionFactory.Options(
    // Always the daemon. No embedded fallback: see the note above.
    preference: .daemon,
    socketPath: value(for: "socket") ?? SocketLocation.defaultSocketPath,
    clientName: "claude-desktop-mcp",
    clientVersion: "0.1.0",
    // Reads and actions, but *not* approval: a reasoning client is not an approval authority.
    capabilities: [.events],
    reconnect: .init(maximumAttempts: 3)
)

do {
    let session = try await RobotSessionFactory.connect(options, logger: logger)
    logger.notice("mcp", "connected to airobotd", ["socket": options.socketPath])
    let server = MCPServer(
        robot: session.robot,
        allowScreenshots: has("allow-screenshots"),
        logger: logger
    )
    await MCPRuntime(server: server).run()
    await session.shutdown()
} catch {
    // The server is not usable without the daemon. Say so on stderr — Claude Desktop surfaces a
    // server that exits at startup — and leave, rather than pretending to serve tools that cannot
    // work.
    FileHandle.standardError.write(Data("airobot-mcp: could not connect to airobotd: \(error)\n".utf8))
    FileHandle.standardError.write(Data("start the daemon with `airobotd`, then reconnect.\n".utf8))
    exit(1)
}
