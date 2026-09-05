import Foundation

/// Geometry types owned by the robot, deliberately independent of CoreGraphics.
///
/// The state graph is normalized across perception sources — accessibility, DOM, OCR — and
/// only one of those speaks CGRect. Owning the type keeps `RobotKit` free of platform imports
/// and keeps the models trivially `Codable` for skill persistence and reasoning payloads.
public struct RobotPoint: Hashable, Sendable, Codable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = RobotPoint(x: 0, y: 0)
}

public struct RobotSize: Hashable, Sendable, Codable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public static let zero = RobotSize(width: 0, height: 0)
    public var area: Double { max(0, width) * max(0, height) }
}

/// A rectangle in the macOS global display coordinate space used by the Accessibility API:
/// origin top-left of the primary display, y growing downward.
public struct RobotRect: Hashable, Sendable, Codable {
    public var origin: RobotPoint
    public var size: RobotSize

    public init(origin: RobotPoint, size: RobotSize) {
        self.origin = origin
        self.size = size
    }

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.init(origin: RobotPoint(x: x, y: y), size: RobotSize(width: width, height: height))
    }

    public static let zero = RobotRect(x: 0, y: 0, width: 0, height: 0)

    public var minX: Double { origin.x }
    public var minY: Double { origin.y }
    public var maxX: Double { origin.x + size.width }
    public var maxY: Double { origin.y + size.height }
    public var midX: Double { origin.x + size.width / 2 }
    public var midY: Double { origin.y + size.height / 2 }
    public var center: RobotPoint { RobotPoint(x: midX, y: midY) }
    public var area: Double { size.area }
    public var isEmpty: Bool { size.width <= 0 || size.height <= 0 }

    public func contains(_ point: RobotPoint) -> Bool {
        point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }

    public func intersects(_ other: RobotRect) -> Bool {
        minX < other.maxX && other.minX < maxX && minY < other.maxY && other.minY < maxY
    }

    /// Euclidean distance between rectangle centers. Used by the finder for spatial
    /// disambiguation ("the button next to this label").
    public func centerDistance(to other: RobotRect) -> Double {
        let dx = center.x - other.center.x
        let dy = center.y - other.center.y
        return (dx * dx + dy * dy).squareRoot()
    }
}
