import Foundation

/// Aliya's brain: Claude Code, headless — no API key.
///
/// The body (this app) is deterministic and local. For "answer anything, do anything" it needs a
/// mind, and this is it: a shell-out to the `claude` CLI, which runs on the person's own Claude
/// subscription rather than a key the robot holds. Claude is handed the airobot MCP tools, so the
/// same model that *answers* a question can *act* on the Mac to satisfy it — "what's on my screen",
/// "open my project and run it", "read this page and summarise it" become one request.
///
/// Nothing here weakens the body's safety: the brain proposes through the very same tools any MCP
/// client uses, `--allowedTools` scopes it to the airobot server alone (never arbitrary shell), and
/// the robot's own approval floor still gates every high-risk action it triggers.
///
/// The deterministic flows still run first — they are instant and free. The brain is the tier below
/// them: reached only when no local flow claimed the request.
struct ClaudeBrain {

    let claudePath: URL
    let mcpServerPath: String

    struct Reply: Sendable { let text: String; let costUSD: Double? }

    enum BrainError: Error, CustomStringConvertible {
        case notInstalled
        case failed(String)
        var description: String {
            switch self {
            case .notInstalled:
                return "Claude Code isn't installed — install it, or connect Claude Desktop instead."
            case .failed(let why): return why
            }
        }
    }

    /// Find the `claude` binary, or nil if Claude Code is not installed.
    static func locate(mcpServerPath: String) -> ClaudeBrain? {
        let home = NSHomeDirectory()
        let candidates = [
            "\(home)/.local/bin/claude", "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude", "\(home)/.claude/local/claude",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return ClaudeBrain(claudePath: URL(fileURLWithPath: path), mcpServerPath: mcpServerPath)
        }
        return nil
    }

    func ask(_ prompt: String) async throws -> Reply {
        let mcpConfig = "{\"mcpServers\":{\"airobot\":{\"type\":\"stdio\",\"command\":"
            + "\"\(mcpServerPath)\",\"args\":[\"--allow-screenshots\"]}}}"
        let system = "You are Aliya, this Mac's on-device assistant with a body you control "
            + "through the airobot tools. Be warm, concise, and speak in the first person. For "
            + "anything that needs seeing or doing on this Mac, use the airobot tools "
            + "(computer_state, find, perform, read_screen, screenshot, launch_application, "
            + "task_start, wait_for). Prefer structured reads over screenshots. Answer plainly; "
            + "no markdown headers."

        let process = Process()
        process.executableURL = claudePath
        process.arguments = [
            "-p", prompt,
            "--append-system-prompt", system,
            "--mcp-config", mcpConfig,
            "--allowedTools", "mcp__airobot",
            "--disallowedTools", "Bash Edit Write",
            "--output-format", "json",
            "--max-turns", "40",
            "--max-budget-usd", "3.00",
        ]
        // A clean, login-like PATH so `claude` finds node the way the user's shell would — and,
        // critically, the CLAUDE_CODE_* family stripped. If Aliya was itself launched from inside
        // a Claude Code session, those variables are inherited, and they make the child `claude`
        // believe it is a *nested* session, which silently disables its MCP servers. Removing them
        // is the difference between the brain having Aliya's tools and hallucinating without them.
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("CLAUDE") || key == "CLAUDECODE"
            || key == "MCP_CONNECTION_NONBLOCKING" || key == "AI_AGENT" {
            environment.removeValue(forKey: key)
        }
        environment["PATH"] = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:"
            + "/usr/bin:/bin:\(environment["PATH"] ?? "")"
        process.environment = environment

        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()

        do { try process.run() } catch { throw BrainError.failed(error.localizedDescription) }

        let data = try await readToEnd(output.fileHandleForReading)
        process.waitUntilExit()

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let raw = String(decoding: data, as: UTF8.self)
            throw BrainError.failed(raw.isEmpty ? "the brain gave no answer" : String(raw.prefix(300)))
        }
        if let isError = root["is_error"] as? Bool, isError {
            throw BrainError.failed((root["result"] as? String) ?? "the brain reported an error")
        }
        let text = (root["result"] as? String) ?? "…"
        return Reply(text: text, costUSD: root["total_cost_usd"] as? Double)
    }

    private func readToEnd(_ handle: FileHandle) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let data = handle.readDataToEndOfFile()
                continuation.resume(returning: data)
            }
        }
    }
}
