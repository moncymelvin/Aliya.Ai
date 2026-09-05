import Foundation
import RobotKit

/// Something that looks at a frame and says what it sees.
///
/// The extension point. Everything in the first implementation is deterministic — differencing,
/// template matching, colour thresholds — because those are cheap, explainable and correct
/// often enough to be useful, and because starting with a model would mean starting with
/// something that cannot run in a 16-millisecond budget and cannot say why it was wrong.
///
/// A local ML detector is a `FrameProcessor` like any other: it receives the same buffer and
/// returns the same `VisualObservation`s, and nothing in `RealtimeController`, the tracker or the
/// world state changes to accommodate it. That is the whole reason this protocol exists rather
/// than the controller calling the detectors directly.
///
/// Implementations must be fast and must not block. The controller runs them in order on the
/// capture callback's queue; a processor that takes longer than the frame interval drops frames
/// for everything else.
public protocol FrameProcessor: AnyObject, Sendable {
    /// A short, stable name, used in metrics and in log lines.
    var identifier: String { get }

    /// How often this needs to run.
    ///
    /// Not every processor belongs on every frame. Differencing is cheap enough for 60 Hz; text
    /// recognition is not, and running it at 4 Hz costs a fifteenth as much while missing nothing
    /// a person could read anyway.
    var frameInterval: Int { get }

    /// Examine one frame. Called on the capture queue, with a strict time budget.
    func process(_ buffer: FrameBuffer, info: FrameInfo) -> [VisualObservation]

    /// Forget what was learned from previous frames.
    ///
    /// Called when a session starts or the target changes. It clears *derived* state — the
    /// previous frame, a running average — and never configuration. A processor that threw away
    /// its templates here would be un-configured by the very act of starting the loop, which is
    /// exactly the bug this wording exists to prevent.
    func reset()
}

public extension FrameProcessor {
    var frameInterval: Int { 1 }
    func reset() {}
}

// MARK: - Differencing

/// Finds what changed between one frame and the next.
///
/// The foundation of the whole realtime subsystem, and the cheapest useful thing a robot can do
/// with pixels: no model, no templates, no assumptions about the application. It answers "is
/// anything happening, and where" in tens of microseconds, which is what makes it affordable to
/// ask sixty times a second.
///
/// Works on a coarse grid rather than per pixel. A per-pixel difference is noisy — antialiasing,
/// a blinking cursor, video compression — and produces thousands of one-pixel "regions" that
/// nothing can use. A grid cell that changes by more than a threshold *is* a region a controller
/// can act on.
public final class DifferenceProcessor: FrameProcessor, @unchecked Sendable {

    public let identifier = "difference"

    /// How different a pixel must be to count. Below this is noise: antialiasing, dithering, the
    /// last bit of a video codec.
    public let pixelThreshold: UInt8
    /// What fraction of a cell's pixels must differ before the cell counts as changed.
    public let cellThreshold: Double
    /// Grid resolution. 40 columns over a 320-wide buffer is 8 pixels per cell, which is about
    /// the size of a UI element once scaled back up.
    public let columns: Int
    public let rows: Int

    private var previous: [UInt8]?
    private var previousSize: (width: Int, height: Int) = (0, 0)
    private let lock = NSLock()

    /// Fraction of cells that changed on the last frame.
    public private(set) var lastChangeRatio: Double = 0

    public init(
        pixelThreshold: UInt8 = 12,
        cellThreshold: Double = 0.10,
        columns: Int = 40,
        rows: Int = 24
    ) {
        self.pixelThreshold = pixelThreshold
        self.cellThreshold = cellThreshold
        self.columns = max(2, columns)
        self.rows = max(2, rows)
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        previous = nil
        lastChangeRatio = 0
    }

    public func process(_ buffer: FrameBuffer, info: FrameInfo) -> [VisualObservation] {
        lock.lock()
        defer { lock.unlock() }

        defer {
            previous = buffer.pixels
            previousSize = (buffer.width, buffer.height)
        }
        guard let previous, previousSize == (buffer.width, buffer.height) else {
            // The first frame of a session, or the first after a resize. Nothing to compare to;
            // reporting the whole frame as "changed" would be true and useless.
            lastChangeRatio = 0
            return []
        }

        let cellWidth = max(1, buffer.width / columns)
        let cellHeight = max(1, buffer.height / rows)
        var changedCells = Set<Int>()
        var changedCount = 0

        buffer.pixels.withUnsafeBufferPointer { current in
            previous.withUnsafeBufferPointer { old in
                for cellY in 0..<rows {
                    let startY = cellY * cellHeight
                    let endY = min(buffer.height, startY + cellHeight)
                    guard startY < endY else { continue }
                    for cellX in 0..<columns {
                        let startX = cellX * cellWidth
                        let endX = min(buffer.width, startX + cellWidth)
                        guard startX < endX else { continue }

                        var differing = 0
                        let needed = Int(Double((endX - startX) * (endY - startY)) * cellThreshold)
                        for y in startY..<endY {
                            let row = y * buffer.width
                            for x in startX..<endX {
                                let index = row + x
                                let delta = Int(current[index]) - Int(old[index])
                                if abs(delta) >= Int(pixelThreshold) {
                                    differing += 1
                                    // Enough to decide; the rest of the cell cannot change the
                                    // answer, and at sixty frames a second that early exit is
                                    // most of the saving.
                                    if differing > needed { break }
                                }
                            }
                            if differing > needed { break }
                        }
                        if differing > needed {
                            changedCells.insert(cellY * columns + cellX)
                            changedCount += 1
                        }
                    }
                }
            }
        }

        lastChangeRatio = Double(changedCount) / Double(columns * rows)
        guard !changedCells.isEmpty else { return [] }

        return Self.merge(cells: changedCells, columns: columns, rows: rows).map { cellRect in
            let bufferRect = RobotRect(
                x: Double(cellRect.minX * cellWidth),
                y: Double(cellRect.minY * cellHeight),
                width: Double(cellRect.width * cellWidth),
                height: Double(cellRect.height * cellHeight)
            )
            return VisualObservation(
                kind: "change",
                frame: info.screenRect(
                    fromBuffer: bufferRect, bufferWidth: buffer.width, bufferHeight: buffer.height
                ),
                confidence: 1.0,
                attributes: ["cells": "\(cellRect.width * cellRect.height)"]
            )
        }
    }

    struct CellRect: Hashable {
        var minX: Int, minY: Int, width: Int, height: Int
    }

    /// Group adjacent changed cells into rectangles.
    ///
    /// Connected components on a grid of a few hundred cells, which is trivial — and the
    /// difference between "412 cells changed" and "a dialog appeared here and a spinner is
    /// turning there", which is what a controller can actually use.
    static func merge(cells: Set<Int>, columns: Int, rows: Int) -> [CellRect] {
        var remaining = cells
        var rectangles: [CellRect] = []

        while let seed = remaining.first {
            remaining.remove(seed)
            var component = [seed]
            var queue = [seed]

            while let index = queue.popLast() {
                let x = index % columns
                let y = index / columns
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, nx < columns, ny >= 0, ny < rows else { continue }
                    let neighbour = ny * columns + nx
                    guard remaining.contains(neighbour) else { continue }
                    remaining.remove(neighbour)
                    component.append(neighbour)
                    queue.append(neighbour)
                }
            }

            let xs = component.map { $0 % columns }
            let ys = component.map { $0 / columns }
            rectangles.append(CellRect(
                minX: xs.min()!, minY: ys.min()!,
                width: xs.max()! - xs.min()! + 1,
                height: ys.max()! - ys.min()! + 1
            ))
        }
        // Largest first: a controller that only looks at one region should look at the biggest.
        return rectangles.sorted { $0.width * $0.height > $1.width * $1.height }
    }
}
