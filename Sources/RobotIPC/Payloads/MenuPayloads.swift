import Foundation
import RobotKit

/// List what is directly inside a menu path.
public struct MenuDescribeParams: Sendable, Hashable, Codable {
    public var application: ApplicationSelector
    /// Empty lists the menu bar itself.
    public var path: [String]

    public init(application: ApplicationSelector, path: [String] = []) {
        self.application = application
        self.path = path
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            application: try container.decode(ApplicationSelector.self, forKey: .application),
            path: try container.decode([String].self, forKey: .path, default: [])
        )
    }
}

public struct MenuDescribeResult: Sendable, Hashable, Codable {
    public var path: [String]
    public var items: [MenuItemDescriptor]

    public init(path: [String] = [], items: [MenuItemDescriptor] = []) {
        self.path = path
        self.items = items
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            path: try container.decode([String].self, forKey: .path, default: []),
            items: try container.decode([MenuItemDescriptor].self, forKey: .items, default: [])
        )
    }
}
