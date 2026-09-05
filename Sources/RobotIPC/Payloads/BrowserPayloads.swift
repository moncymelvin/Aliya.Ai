import Foundation
import RobotKit

public struct BrowserPageParams: Sendable, Hashable, Codable {
    /// Omit for the active tab.
    public var tab: BrowserTabID?

    public init(tab: BrowserTabID? = nil) { self.tab = tab }
}

public struct BrowserTabsResult: Sendable, Hashable, Codable {
    public var tabs: [BrowserTab]

    public init(tabs: [BrowserTab] = []) { self.tabs = tabs }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tabs = try container.decode([BrowserTab].self, forKey: .tabs, default: [])
    }
}

/// What the robot can currently do with a browser.
///
/// Carries the advice as well as the level, because "I cannot read this page" is only useful
/// alongside "here is the one menu item that would change that".
public struct BrowserAccessResult: Sendable, Hashable, Codable {
    public var browser: String
    public var level: BrowserAccessLevel
    public var advice: String?

    public init(browser: String, level: BrowserAccessLevel, advice: String? = nil) {
        self.browser = browser
        self.level = level
        self.advice = advice
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            browser: try container.decode(String.self, forKey: .browser, default: "none"),
            level: try container.decode(BrowserAccessLevel.self, forKey: .level, default: .none),
            advice: try container.decodeIfPresent(String.self, forKey: .advice)
        )
    }
}
