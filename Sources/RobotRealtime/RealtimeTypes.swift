import Foundation
import RobotKit

/// One captured frame, reduced to what analysis actually needs.
///
/// Deliberately *not* the pixels themselves at this level. A frame buffer is large, short-lived
/// and tied to the capture pipeline's memory; passing it around as a value would either copy it
/// sixty times a second or leave the rest of the system holding a pointer into a recycled buffer.
/// Processors receive the buffer directly, and everything downstream receives this.
public struct FrameInfo: Sendable, Hashable, Codable {
    /// Monotonic, starting at zero for each session. Gaps mean dropped frames.
    public var sequence: UInt64
    /// When the frame was captured, not when it was processed.
    public var timestamp: Date
    /// The region of the screen it shows, in points.
    public var region: RobotRect
    /// Pixel dimensions, which may be larger than the region on a Retina display.
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(
        sequence: UInt64,
        timestamp: Date,
        region: RobotRect,
        pixelWidth: Int,
        pixelHeight: Int
    ) {
        self.sequence = sequence
        self.timestamp = timestamp
        self.region = region
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    /// Map a rectangle in the analysis buffer's coordinates onto the screen.
    ///
    /// Analysis runs on a downscaled buffer; everything the robot acts on is in screen points.
    /// One conversion, in one place, for the same reason OCR has one.
    public func screenRect(fromBuffer rect: RobotRect, bufferWidth: Int, bufferHeight: Int) -> RobotRect {
        guard bufferWidth > 0, bufferHeight > 0 else { return region }
        let scaleX = region.size.width / Double(bufferWidth)
        let scaleY = region.size.height / Double(bufferHeight)
        return RobotRect(
            x: region.minX + rect.minX * scaleX,
            y: region.minY + rect.minY * scaleY,
            width: rect.size.width * scaleX,
            height: rect.size.height * scaleY
        )
    }
}

/// Something a processor believes is present in the frame.
///
/// One vocabulary for every kind of local analysis — a changed region, a matched template, a
/// coloured blob, a recognised word — so that the controller, the tracker and the world state do
/// not need to know which processor produced what. A local ML detector added later produces these
/// too, and nothing above this line changes.
public struct VisualObservation: Sendable, Hashable, Codable {
    /// What kind of thing this is: `"change"`, `"template:health-bar"`, `"color:red"`, `"text"`.
    ///
    /// A free string rather than an enum, because the set is open by design: a processor added
    /// tomorrow must not require a change to this type.
    public var kind: String
    /// In screen points.
    public var frame: RobotRect
    public var confidence: Double
    /// The text, when there is any.
    public var text: String?
    /// Whatever the producing processor wants to carry, without inventing a type for it.
    public var attributes: [String: String]

    public init(
        kind: String,
        frame: RobotRect,
        confidence: Double = 1.0,
        text: String? = nil,
        attributes: [String: String] = [:]
    ) {
        self.kind = kind
        self.frame = frame
        self.confidence = min(1, max(0, confidence))
        self.text = text
        self.attributes = attributes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            kind: try container.decode(String.self, forKey: .kind),
            frame: try container.decode(RobotRect.self, forKey: .frame, default: .zero),
            confidence: try container.decode(Double.self, forKey: .confidence, default: 1),
            text: try container.decodeIfPresent(String.self, forKey: .text),
            attributes: try container.decode([String: String].self, forKey: .attributes, default: [:])
        )
    }

    public var describedText: String {
        "\(kind) at \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.size.width))x\(Int(frame.size.height))"
    }
}

/// An observation followed across frames.
public struct TrackedObject: Sendable, Hashable, Codable {
    public var id: Int
    public var kind: String
    public var frame: RobotRect
    /// Points per second, in screen coordinates. Zero until there are two sightings.
    public var velocity: RobotPoint
    public var confidence: Double
    public var text: String?
    public var attributes: [String: String]
    /// How many consecutive frames this has been seen in.
    public var age: Int
    /// How many frames since it was last seen. Non-zero means it is coasting on prediction.
    public var missingFor: Int
    public var firstSeen: Date
    public var lastSeen: Date

    public init(
        id: Int,
        kind: String,
        frame: RobotRect,
        velocity: RobotPoint = RobotPoint(x: 0, y: 0),
        confidence: Double = 1,
        text: String? = nil,
        attributes: [String: String] = [:],
        age: Int = 1,
        missingFor: Int = 0,
        firstSeen: Date = Date(),
        lastSeen: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.frame = frame
        self.velocity = velocity
        self.confidence = confidence
        self.text = text
        self.attributes = attributes
        self.age = age
        self.missingFor = missingFor
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
    }

    public var center: RobotPoint { frame.center }
}

/// What the realtime loop believes about the world right now.
///
/// Local, and deliberately small. This is the state a fast controller reads at frame rate; it is
/// not a scene graph and it is not a history. Anything that needs history keeps its own.
public struct RealtimeWorldState: Sendable, Hashable, Codable {
    public var frame: FrameInfo?
    public var objects: [TrackedObject]
    /// Regions that changed since the previous frame, in screen points.
    public var changedRegions: [RobotRect]
    /// Fraction of the frame that changed, 0...1. The cheapest possible "is anything happening".
    public var changeRatio: Double
    /// How long the frame has looked the same. A still screen is the strongest signal that
    /// whatever was happening has finished.
    public var stableFrames: Int

    public init(
        frame: FrameInfo? = nil,
        objects: [TrackedObject] = [],
        changedRegions: [RobotRect] = [],
        changeRatio: Double = 0,
        stableFrames: Int = 0
    ) {
        self.frame = frame
        self.objects = objects
        self.changedRegions = changedRegions
        self.changeRatio = changeRatio
        self.stableFrames = stableFrames
    }

    public func objects(ofKind kind: String) -> [TrackedObject] {
        objects.filter { $0.kind == kind }
    }

    public func object(named text: String) -> TrackedObject? {
        objects.first { $0.text == text }
    }
}

/// Something worth telling a controller about, at frame rate.
public enum RealtimeEvent: Sendable, Hashable {
    /// The frame changed by more than the configured threshold.
    case regionsChanged([RobotRect], ratio: Double)
    /// A tracked object was seen for the first time.
    case objectAppeared(TrackedObject)
    /// A tracked object moved further than the configured distance.
    case objectMoved(TrackedObject, from: RobotPoint)
    /// A tracked object has not been seen for long enough to call it gone.
    case objectDisappeared(TrackedObject)
    /// Recognised text in a watched region changed.
    case textChanged(region: RobotRect, from: String?, to: String)
    /// Nothing has changed for a while. The signal that an animation or a load has finished.
    case becameStable(frames: Int)
    /// The pipeline could not keep up and skipped frames.
    case framesDropped(count: Int)

    public var describedText: String {
        switch self {
        case .regionsChanged(let regions, let ratio):
            return "\(regions.count) region(s) changed (\(Int(ratio * 100))%)"
        case .objectAppeared(let object): return "appeared: \(object.kind)#\(object.id)"
        case .objectMoved(let object, _): return "moved: \(object.kind)#\(object.id)"
        case .objectDisappeared(let object): return "gone: \(object.kind)#\(object.id)"
        case .textChanged(_, let from, let to): return "text: \(from ?? "—") → \(to)"
        case .becameStable(let frames): return "stable for \(frames) frame(s)"
        case .framesDropped(let count): return "dropped \(count) frame(s)"
        }
    }
}
