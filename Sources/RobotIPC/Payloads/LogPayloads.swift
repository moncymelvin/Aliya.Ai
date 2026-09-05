import Foundation
import RobotKit

public struct LogTailParams: Sendable, Hashable, Codable {
    public var limit: Int
    public var minimumLevel: LogLevel
    /// Only records belonging to this task.
    public var taskID: String?

    public init(limit: Int = 200, minimumLevel: LogLevel = .debug, taskID: String? = nil) {
        self.limit = limit
        self.minimumLevel = minimumLevel
        self.taskID = taskID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        limit = try container.decode(Int.self, forKey: .limit, default: 200)
        minimumLevel = try container.decode(LogLevel.self, forKey: .minimumLevel, default: .debug)
        taskID = try container.decodeIfPresent(String.self, forKey: .taskID)
    }
}

public struct LogTailResult: Sendable, Codable {
    public var events: [LogEvent]

    public init(events: [LogEvent]) {
        self.events = events
    }
}
