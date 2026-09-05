import Foundation
import RobotIPC

/// The Model Context Protocol's wire shapes, as far as this server needs them.
///
/// MCP is JSON-RPC 2.0 over stdio, newline-delimited — the same framing discipline the robot's
/// own protocol uses, with a different vocabulary on top. This file is deliberately small: the
/// server implements the subset a real client (Claude Desktop) exercises — initialize, tools,
/// resources, ping — and answers everything else with a proper JSON-RPC error rather than
/// pretending to a capability it does not have.
public enum MCPWire {

    /// The protocol revisions this server knows. The reply echoes the client's requested version
    /// when it is one of these; otherwise it answers with the newest it speaks, as the
    /// specification directs, and the client decides whether to continue.
    public static let knownProtocolVersions: Set<String> = [
        "2024-11-05", "2025-03-26", "2025-06-18",
    ]
    public static let preferredProtocolVersion = "2025-06-18"

    /// One incoming message, classified.
    public struct Incoming: Sendable {
        public var id: JSONValue?
        public var method: String
        public var params: JSONValue?

        public var isNotification: Bool { id == nil }
    }

    public enum WireError: Error, CustomStringConvertible {
        case unparseable(String)
        case notARequest(String)

        public var description: String {
            switch self {
            case .unparseable(let detail): return "unparseable JSON: \(detail)"
            case .notARequest(let detail): return "not a JSON-RPC request: \(detail)"
            }
        }
    }

    public static func parse(_ line: String) throws -> Incoming {
        let data = Data(line.utf8)
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw WireError.unparseable("\(error)")
        }
        guard case .object(let object) = value else {
            throw WireError.notARequest("top level is not an object")
        }
        guard case .string(let method)? = object["method"] else {
            // A bare response from the client (to a server-initiated request) would land here;
            // this server never initiates requests, so anything without a method is malformed.
            throw WireError.notARequest("no method")
        }
        return Incoming(id: object["id"], method: method, params: object["params"])
    }

    // MARK: - Building replies

    public static func response(id: JSONValue, result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    public static func error(id: JSONValue?, code: Int, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"),
            "id": id ?? .null,
            "error": .object(["code": .int(code), "message": .string(message)]),
        ])
    }

    public static func encode(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    // JSON-RPC error codes.
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603

    // MARK: - Tool results

    /// What a tool produced. Text always; an image only from the one tool allowed to make one.
    public struct ToolReply: Sendable {
        public var text: String
        public var isError: Bool
        public var imagePNGBase64: String?

        public init(text: String, isError: Bool = false, imagePNGBase64: String? = nil) {
            self.text = text
            self.isError = isError
            self.imagePNGBase64 = imagePNGBase64
        }

        /// Failures are results, not protocol errors: the model is supposed to read them and
        /// adapt, and a JSON-RPC error would be swallowed by the client instead.
        public static func failure(_ text: String) -> ToolReply { ToolReply(text: text, isError: true) }

        public var asResult: JSONValue {
            var content: [JSONValue] = [
                .object(["type": .string("text"), "text": .string(text)]),
            ]
            if let image = imagePNGBase64 {
                content.append(.object([
                    "type": .string("image"),
                    "data": .string(image),
                    "mimeType": .string("image/png"),
                ]))
            }
            var body: [String: JSONValue] = ["content": .array(content)]
            if isError { body["isError"] = .bool(true) }
            return .object(body)
        }
    }
}
