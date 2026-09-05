import Foundation
import RobotKit

/// Recognise the text in a window or a region of the screen.
public struct ScreenReadParams: Sendable, Hashable, Codable {
    public var target: CaptureTarget

    public init(target: CaptureTarget = .focusedWindow) {
        self.target = target
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(target: try container.decode(CaptureTarget.self, forKey: .target, default: .focusedWindow))
    }
}
