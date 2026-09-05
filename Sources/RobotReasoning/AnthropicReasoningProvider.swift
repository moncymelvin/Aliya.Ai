import Foundation
import RobotKit

/// A `ReasoningProvider` backed by the Anthropic Messages API.
///
/// One implementation of a provider-agnostic protocol, and nothing above this module knows it
/// exists — `RobotEngine` holds an `any ReasoningProvider`, and `RobotKit` cannot even see this
/// file. Swapping in OpenAI, Gemini or a local model is a change to one line of wiring.
///
/// ## Why raw HTTP
///
/// There is no official Anthropic SDK for Swift. Rather than take a community package into a
/// process that holds accessibility permission, this speaks the documented REST API directly
/// with `URLSession`.
///
/// ## Why a forced tool call rather than "reply in JSON"
///
/// The response has to be machine-parseable every single time — a plan that fails to parse is a
/// wasted round trip and a stalled task. Declaring a tool with `strict: true` and forcing it
/// with `tool_choice` makes the API itself guarantee the shape, so there is no prose to strip,
/// no fenced code block to unwrap, and no retry loop for malformed output.
public struct AnthropicReasoningProvider: ReasoningProvider {
    public let identifier = "anthropic"
    public let modelDescription: String

    private let apiKey: String
    private let model: String
    private let maxTokens: Int
    private let effort: String
    private let baseURL: URL
    private let session: URLSession
    private let logger: RobotLogger

    /// Anthropic's REST API version header. Fixed, not a model version.
    private static let apiVersion = "2023-06-01"

    public init(
        apiKey: String,
        model: String = "claude-opus-5",
        maxTokens: Int = 4096,
        effort: String = "medium",
        baseURL: URL = URL(string: "https://api.anthropic.com/v1/messages")!,
        timeout: TimeInterval = 120,
        logger: RobotLogger = .disabled
    ) {
        self.apiKey = apiKey
        self.model = model
        self.modelDescription = model
        self.maxTokens = maxTokens
        self.effort = effort
        self.baseURL = baseURL
        self.logger = logger

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        // The robot may be driving a machine with flaky networking; a stuck reasoning call must
        // not become a stuck task.
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    /// Build from the environment, returning nil when no key is present.
    ///
    /// The keychain is the preferred home for this — see `CredentialStore` — but a great deal of
    /// tooling supplies keys through the environment and refusing to read them would only mean
    /// the robot did not work. What this does not do is stay quiet about it: the key is
    /// registered for redaction the moment it is read, so it cannot reappear in a log, an action
    /// record, or a prompt.
    public static func fromEnvironment(
        model: String = "claude-opus-5",
        logger: RobotLogger = .disabled
    ) -> AnthropicReasoningProvider? {
        let environment = ProcessInfo.processInfo.environment
        guard let key = environment["ANTHROPIC_API_KEY"], !key.isEmpty else { return nil }
        SecretRegistry.register(["ANTHROPIC_API_KEY": key])
        return AnthropicReasoningProvider(
            apiKey: key,
            model: environment["AIROBOT_REASONING_MODEL"] ?? model,
            logger: logger
        )
    }

    public func isAvailable() async -> Bool { !apiKey.isEmpty }

    // MARK: - Request

    public func reason(about context: ReasoningContext) async throws -> ReasoningResponse {
        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")

        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            // Adaptive thinking; `budget_tokens` is rejected on current models. Effort is where
            // depth is controlled, and `medium` is the right default for "look at this state and
            // tell me what to try next" — this is not a research task.
            "thinking": ["type": "adaptive"],
            "output_config": ["effort": effort],
            "system": Self.systemPrompt,
            "tools": [Self.planToolDefinition(availableActions: context.availableActions)],
            "tool_choice": ["type": "tool", "name": Self.planToolName],
            "messages": [
                ["role": "user", "content": Self.renderContext(context)],
            ],
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])

        let started = Date()
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw RobotError.reasoningUnavailable("request failed: \(error.localizedDescription)")
        }

        guard let http = response as? HTTPURLResponse else {
            throw RobotError.reasoningUnavailable("no HTTP response")
        }

        guard (200..<300).contains(http.statusCode) else {
            let message = Self.errorMessage(from: data) ?? String(data: data.prefix(500), encoding: .utf8) ?? "unknown"
            // Distinguish "ask again later" from "this will never work": the orchestrator gives
            // up on the latter rather than burning retries.
            if http.statusCode == 429 || http.statusCode >= 500 {
                throw RobotError.reasoningUnavailable("HTTP \(http.statusCode) (retryable): \(message)")
            }
            throw RobotError.reasoningRejected("HTTP \(http.statusCode): \(message)")
        }

        logger.debug("reasoning", "received response", [
            "provider": identifier,
            "model": model,
            "ms": String(format: "%.0f", Date().timeIntervalSince(started) * 1000),
            "bytes": "\(data.count)",
        ])

        return try parse(data)
    }

    // MARK: - Response parsing

    private func parse(_ data: Data) throws -> ReasoningResponse {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RobotError.reasoningRejected("response was not JSON")
        }

        // A safety decline arrives as HTTP 200 with this stop reason, not as an error status.
        if let stopReason = root["stop_reason"] as? String, stopReason == "refusal" {
            let explanation = (root["stop_details"] as? [String: Any])?["explanation"] as? String
            throw RobotError.reasoningRejected("provider declined the request: \(explanation ?? "no explanation given")")
        }

        guard let content = root["content"] as? [[String: Any]] else {
            throw RobotError.reasoningRejected("response contained no content blocks")
        }

        guard let toolUse = content.first(where: { block in
            (block["type"] as? String) == "tool_use" && (block["name"] as? String) == Self.planToolName
        }), let input = toolUse["input"] as? [String: Any] else {
            // Forced tool_choice makes this close to impossible, but the API is a remote service
            // and treating its output as guaranteed would be exactly the mistake this design is
            // trying to avoid elsewhere.
            let text = content.compactMap { $0["text"] as? String }.joined(separator: " ")
            throw RobotError.reasoningRejected(
                "expected a \(Self.planToolName) tool call, got: \(text.prefix(300))"
            )
        }

        let actions = (input["next_actions"] as? [[String: Any]] ?? []).map { raw in
            ProposedAction(
                intent: raw["intent"] as? String ?? "",
                target: raw["target"] as? String,
                text: raw["text"] as? String,
                path: raw["path"] as? String,
                application: raw["application"] as? String,
                url: raw["url"] as? String,
                command: raw["command"] as? String,
                reason: raw["reason"] as? String
            )
        }

        return ReasoningResponse(
            analysis: input["analysis"] as? String ?? "",
            recommendedGoal: (input["recommended_goal"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            nextActions: actions,
            confidence: input["confidence"] as? Double ?? 0.5,
            blocked: (input["blocked"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            providerDescription: "\(identifier)/\(model)"
        )
    }

    private static func errorMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return nil }
        let type = error["type"] as? String ?? "error"
        let message = error["message"] as? String ?? "no message"
        return "\(type): \(message)"
    }

    // MARK: - Prompt

    private static let planToolName = "propose_plan"

    /// The system prompt.
    ///
    /// Its whole job is to establish the division of labour the architecture depends on: the
    /// model is a consultant that reads structured state and names next steps, not an operator
    /// that drives the machine. It is told it cannot see the screen, because it cannot.
    private static let systemPrompt = """
    You are the reasoning consultant for a local macOS automation robot.

    The robot controls the computer itself. You do not. You never see screenshots and you never \
    move a mouse. What you receive is a structured summary of the computer's current state, what \
    the robot has already tried, and what went wrong. What you return is a short analysis and a \
    small number of next actions, chosen from a fixed vocabulary.

    Rules:
    - Choose actions only from the provided list. Anything else is discarded by the robot.
    - Refer to on-screen elements by the visible names given in the state summary. Do not invent \
      element names; if the thing you want is not listed, the robot cannot see it either — say so \
      in your analysis and propose an action that would reveal it, such as observe or scroll.
    - Prefer the smallest number of steps that makes real progress. Two or three good actions beat \
      a speculative ten-step plan, because the robot re-consults after each batch.
    - Prefer deterministic approaches over clicking through interfaces where the vocabulary offers \
      one.
    - If the goal cannot be achieved from this state, set "blocked" and explain why. That is a \
      useful answer, not a failure.
    - Be concrete about causes in your analysis. "The build failed because no signing certificate \
      is selected" is useful; "something went wrong" is not.
    """

    private static func planToolDefinition(availableActions: [ReasoningContext.AvailableAction]) -> [String: Any] {
        let vocabulary = availableActions.map(\.name)
        let described = availableActions
            .map { "\($0.name)(\($0.parameters.joined(separator: ", "))): \($0.description)" }
            .joined(separator: "\n")

        // `strict: true` requires `additionalProperties: false` and an explicit `required` list;
        // together they make the API validate the plan's shape before it ever reaches the robot.
        return [
            "name": planToolName,
            "description": "Return your analysis and the next actions the robot should take.",
            "strict": true,
            "input_schema": [
                "type": "object",
                "additionalProperties": false,
                "required": ["analysis", "next_actions", "confidence"],
                "properties": [
                    "analysis": [
                        "type": "string",
                        "description": "Why the current state looks the way it does, and what should happen next.",
                    ],
                    "recommended_goal": [
                        "type": "string",
                        "description": "A restatement of the goal, if the original should be adjusted. Empty otherwise.",
                    ],
                    "blocked": [
                        "type": "string",
                        "description": "Why the goal cannot be achieved from here. Empty if it can.",
                    ],
                    "confidence": [
                        "type": "number",
                        "description": "How confident you are in this plan, 0 to 1.",
                    ],
                    "next_actions": [
                        "type": "array",
                        "description": "Actions for the robot to carry out, in order.\nAvailable actions:\n\(described)",
                        "items": [
                            "type": "object",
                            "additionalProperties": false,
                            "required": ["intent"],
                            "properties": [
                                "intent": ["type": "string", "enum": vocabulary],
                                "target": ["type": "string", "description": "Visible name of the UI element."],
                                "text": ["type": "string", "description": "Text to enter, or a scroll direction."],
                                "path": ["type": "string", "description": "Filesystem path."],
                                "application": ["type": "string", "description": "Application name or bundle identifier."],
                                "url": ["type": "string", "description": "A URL."],
                                "command": ["type": "string", "description": "A shell command, if permitted."],
                                "reason": ["type": "string", "description": "Why this action."],
                            ],
                        ],
                    ],
                ],
            ],
        ]
    }

    /// Render the context as compact text.
    ///
    /// Plain sections rather than JSON: this is prose for a reader, and the structured half of
    /// the exchange is the tool schema on the way back.
    private static func renderContext(_ context: ReasoningContext) -> String {
        var sections: [String] = []

        sections.append("## Goal\n\(context.goal)")
        sections.append("## Current computer state\n\(context.currentState)")

        if !context.attempts.isEmpty {
            let lines = context.attempts.map { attempt -> String in
                var line = "- \(attempt.succeeded ? "OK" : "FAILED"): \(attempt.intent)"
                if let method = attempt.method { line += " [via \(method)]" }
                if let error = attempt.error { line += "\n    error: \(error)" }
                return line
            }
            sections.append("## What the robot has already tried\n" + lines.joined(separator: "\n"))
        }

        if !context.errors.isEmpty {
            sections.append("## Errors\n" + context.errors.map { "- \($0)" }.joined(separator: "\n"))
        }

        if !context.recentEvents.isEmpty {
            sections.append("## Recent state changes\n" + context.recentEvents.map { "- \($0)" }.joined(separator: "\n"))
        }

        if !context.notes.isEmpty {
            let lines = context.notes.sorted { $0.key < $1.key }.map { "### \($0.key)\n\($0.value)" }
            sections.append("## Additional context\n" + lines.joined(separator: "\n\n"))
        }

        sections.append(
            "## Available actions\n"
                + context.availableActions
                    .map { "- \($0.name)(\($0.parameters.joined(separator: ", "))): \($0.description)" }
                    .joined(separator: "\n")
        )

        return sections.joined(separator: "\n\n")
    }
}
