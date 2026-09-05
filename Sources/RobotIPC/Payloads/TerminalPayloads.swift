import Foundation
import RobotKit

/// Read from an open shell session.
///
/// Only reading is its own method. Opening, writing and closing are `action.perform` with a
/// terminal intent, so that everything the robot *does* to the machine passes the same approval,
/// safety and audit path — a shell that could be driven through a side door would be a way
/// around all three.
public struct TerminalReadParams: Sendable, Hashable, Codable {
    public var session: TerminalSessionID
    /// Return only what arrived after this cursor. Omit for everything still in scrollback.
    public var cursor: Int?

    public init(session: TerminalSessionID, cursor: Int? = nil) {
        self.session = session
        self.cursor = cursor
    }
}

public struct TerminalListResult: Sendable, Hashable, Codable {
    public var sessions: [TerminalSessionInfo]

    public init(sessions: [TerminalSessionInfo] = []) {
        self.sessions = sessions
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessions = try container.decode([TerminalSessionInfo].self, forKey: .sessions, default: [])
    }
}
