import Foundation

/// Everything Aliya heard, understood, said and was handed — one line of JSON per event.
///
/// This exists because of a specific, repeated failure: "I said hello and nothing happened." With
/// no record of what the microphone heard, what the wake-word matcher made of it, and what came
/// back, every such report is a guess. The robot already logs its *actions* to `robot.jsonl`; this
/// logs the *conversation* around them, which is the half that was missing.
///
/// It is local, append-only, plain JSONL, and safe to delete at any time — nothing depends on it.
enum ConversationLog {

    static let url: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AIRobot/conversation.jsonl")

    /// Built per call rather than shared: `ISO8601DateFormatter` is not `Sendable`, and a logging
    /// aid is not worth a lock or an actor hop.
    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    /// - Parameters:
    ///   - role: who produced it — `user`, `aliya`, or `robot`.
    ///   - kind: what it is — `heard`, `partial`, `command`, `said`, `output`, `image`, `error`.
    static func append(role: String, kind: String, text: String, meta: [String: String] = [:]) {
        var entry: [String: Any] = [
            "at": timestamp(),
            "role": role,
            "kind": kind,
            "text": text,
        ]
        for (key, value) in meta { entry[key] = value }

        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        let line = Data((json + "\n").utf8)

        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }

    /// Wipe the transcript — it is a debugging aid, not a record anyone should be stuck with.
    static func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}
