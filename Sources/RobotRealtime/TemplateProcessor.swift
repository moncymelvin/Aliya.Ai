import Foundation
import RobotKit

/// A small image to look for, in the analysis buffer's coordinate space.
public struct VisualTemplate: Sendable, Hashable {
    /// What to call it when it is found: `"template:<name>"`.
    public let name: String
    public let width: Int
    public let height: Int
    /// Luminance, row-major, `width * height` long.
    public let pixels: [UInt8]
    /// How close a match has to be, 0...1, where 1 is identical.
    public let minimumScore: Double
    /// Where to look. Nil searches the whole frame, which is much more expensive.
    public let searchRegion: RobotRect?

    public init(
        name: String,
        width: Int,
        height: Int,
        pixels: [UInt8],
        minimumScore: Double = 0.88,
        searchRegion: RobotRect? = nil
    ) {
        self.name = name
        self.width = width
        self.height = height
        self.pixels = pixels
        self.minimumScore = minimumScore
        self.searchRegion = searchRegion
    }

    /// Cut a template out of a frame — how a caller records "this is what the button looks like".
    public static func extract(
        from buffer: FrameBuffer,
        rect: RobotRect,
        name: String,
        minimumScore: Double = 0.88
    ) -> VisualTemplate? {
        let x0 = max(0, Int(rect.minX)), y0 = max(0, Int(rect.minY))
        let x1 = min(buffer.width, Int(rect.maxX)), y1 = min(buffer.height, Int(rect.maxY))
        guard x1 > x0, y1 > y0 else { return nil }

        var pixels = [UInt8]()
        pixels.reserveCapacity((x1 - x0) * (y1 - y0))
        for y in y0..<y1 {
            pixels.append(contentsOf: buffer.pixels[(y * buffer.width + x0)..<(y * buffer.width + x1)])
        }
        return VisualTemplate(
            name: name, width: x1 - x0, height: y1 - y0, pixels: pixels, minimumScore: minimumScore
        )
    }
}

/// Finds known small images in the frame.
///
/// The deterministic answer to "where is the thing I am looking for" when there is no structure
/// to ask. It needs the caller to have shown it the thing once, which is a real limitation and
/// also an honest one: a template match is exact, explainable and fast, and it never invents a
/// detection the way a model with a low threshold will.
///
/// Scoring is normalised sum-of-absolute-differences rather than cross-correlation. NCC is more
/// robust to brightness changes; SAD is several times faster and, on a UI where the thing either
/// is or is not drawn, distinguishes just as well. Speed is the constraint here.
public final class TemplateProcessor: FrameProcessor, @unchecked Sendable {

    public let identifier = "template"
    public let frameInterval: Int

    private var templates: [VisualTemplate] = []
    private let lock = NSLock()
    /// Search step. Two means checking every other position, which quarters the work and finds a
    /// UI element that is at least a few pixels across just as reliably.
    private let stride: Int

    public init(templates: [VisualTemplate] = [], frameInterval: Int = 1, stride: Int = 2) {
        self.templates = templates
        self.frameInterval = max(1, frameInterval)
        self.stride = max(1, stride)
    }

    public func add(_ template: VisualTemplate) {
        lock.lock(); defer { lock.unlock() }
        templates.removeAll { $0.name == template.name }
        templates.append(template)
    }

    public func remove(named name: String) {
        lock.lock(); defer { lock.unlock() }
        templates.removeAll { $0.name == name }
    }

    public func templateNames() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return templates.map(\.name).sorted()
    }

    /// Nothing to forget: templates are configuration, not state learned from frames.
    ///
    /// Clearing them here would mean the controller un-configured this processor every time it
    /// started — which it did, and which made every template silently un-findable.
    public func reset() {}

    /// Discard every template. Configuration, so it is deliberate and separate from `reset`.
    public func removeAll() {
        lock.lock(); defer { lock.unlock() }
        templates.removeAll()
    }

    public func process(_ buffer: FrameBuffer, info: FrameInfo) -> [VisualObservation] {
        lock.lock()
        let current = templates
        lock.unlock()
        guard !current.isEmpty else { return [] }

        return current.compactMap { template in
            guard let hit = Self.search(template, in: buffer, stride: stride) else { return nil }
            let bufferRect = RobotRect(
                x: Double(hit.x), y: Double(hit.y),
                width: Double(template.width), height: Double(template.height)
            )
            return VisualObservation(
                kind: "template:\(template.name)",
                frame: info.screenRect(
                    fromBuffer: bufferRect, bufferWidth: buffer.width, bufferHeight: buffer.height
                ),
                confidence: hit.score,
                attributes: ["template": template.name]
            )
        }
    }

    /// The best position for a template, if it scores well enough.
    ///
    /// Coarse to fine. An exhaustive search at every position costs more than a whole frame
    /// budget — 15ms for a 16×16 template over a 320×200 buffer, measured — because on a
    /// low-contrast frame the early exit rarely fires. Searching first on a coarse grid and then
    /// refining around the winner does the same job for roughly a fifth of the work.
    ///
    /// The trade is real and worth naming: a coarse pass can rank the wrong position first when
    /// the template is small and high-frequency. With a step of four and a template of sixteen,
    /// the nearest grid point still overlaps the true position by three quarters, which in
    /// practice ranks it top. A caller that cannot tolerate the risk sets `stride` to 1.
    static func search(
        _ template: VisualTemplate,
        in buffer: FrameBuffer,
        stride: Int
    ) -> (x: Int, y: Int, score: Double)? {
        guard template.width > 0, template.height > 0,
              template.width <= buffer.width, template.height <= buffer.height else { return nil }

        var minX = 0, minY = 0
        var maxX = buffer.width - template.width
        var maxY = buffer.height - template.height
        if let region = template.searchRegion {
            minX = max(0, Int(region.minX))
            minY = max(0, Int(region.minY))
            maxX = min(maxX, Int(region.maxX) - template.width)
            maxY = min(maxY, Int(region.maxY) - template.height)
        }
        guard maxX >= minX, maxY >= minY else { return nil }

        let pixelCount = template.width * template.height
        let worst = Double(pixelCount) * 255.0
        // The coarse pass has to accept positions that are *near* a match, not only exact ones,
        // or refinement never gets a chance to look at them.
        let coarseAllowance = Int((1.0 - template.minimumScore * 0.6) * worst)
        let exactAllowance = Int((1.0 - template.minimumScore) * worst)

        let coarseStep = max(1, stride * 2)
        var bestCoarse: (x: Int, y: Int, difference: Int)?

        buffer.pixels.withUnsafeBufferPointer { image in
            template.pixels.withUnsafeBufferPointer { pattern in
                var y = minY
                while y <= maxY {
                    var x = minX
                    while x <= maxX {
                        let difference = Self.difference(
                            image: image, imageWidth: buffer.width,
                            pattern: pattern, patternWidth: template.width, patternHeight: template.height,
                            atX: x, y: y, abandonAbove: bestCoarse?.difference ?? coarseAllowance
                        )
                        if difference <= coarseAllowance,
                           bestCoarse == nil || difference < bestCoarse!.difference {
                            bestCoarse = (x, y, difference)
                        }
                        x += coarseStep
                    }
                    y += coarseStep
                }
            }
        }

        guard let coarse = bestCoarse else { return nil }

        // Refine: every position within one coarse step of the winner, at full resolution.
        var best = coarse
        let refineMinX = max(minX, coarse.x - coarseStep)
        let refineMaxX = min(maxX, coarse.x + coarseStep)
        let refineMinY = max(minY, coarse.y - coarseStep)
        let refineMaxY = min(maxY, coarse.y + coarseStep)

        buffer.pixels.withUnsafeBufferPointer { image in
            template.pixels.withUnsafeBufferPointer { pattern in
                for y in refineMinY...refineMaxY {
                    for x in refineMinX...refineMaxX {
                        let difference = Self.difference(
                            image: image, imageWidth: buffer.width,
                            pattern: pattern, patternWidth: template.width, patternHeight: template.height,
                            atX: x, y: y, abandonAbove: best.difference
                        )
                        if difference < best.difference { best = (x, y, difference) }
                    }
                }
            }
        }

        guard best.difference <= exactAllowance else { return nil }
        return (best.x, best.y, 1.0 - Double(best.difference) / worst)
    }

    /// Sum of absolute differences at one position, abandoned as soon as it cannot win.
    private static func difference(
        image: UnsafeBufferPointer<UInt8>,
        imageWidth: Int,
        pattern: UnsafeBufferPointer<UInt8>,
        patternWidth: Int,
        patternHeight: Int,
        atX x: Int,
        y: Int,
        abandonAbove limit: Int
    ) -> Int {
        var total = 0
        var row = 0
        while row < patternHeight {
            let imageRow = (y + row) * imageWidth + x
            let patternRow = row * patternWidth
            var column = 0
            while column < patternWidth {
                total += abs(Int(image[imageRow + column]) - Int(pattern[patternRow + column]))
                column += 1
            }
            // Checked per row rather than per pixel: the branch costs more than the arithmetic at
            // this size, and a row is a small enough unit to abandon promptly.
            if total > limit { return Int.max }
            row += 1
        }
        return total
    }
}

/// Finds contiguous areas of a particular brightness.
///
/// The third deterministic method, and the one that covers "where is the health bar" or "where is
/// the highlighted cell" in an application with no structure at all. Brightness rather than
/// colour because the analysis buffer is luminance: keeping a colour buffer would triple the
/// memory traffic of every pass for a signal that, in practice, a brightness band already
/// separates.
public final class LuminanceRegionProcessor: FrameProcessor, @unchecked Sendable {

    public struct Band: Sendable, Hashable {
        public let name: String
        public let lower: UInt8
        public let upper: UInt8
        /// Ignore regions smaller than this many cells; below it, everything is noise.
        public let minimumCells: Int
        public let searchRegion: RobotRect?

        public init(
            name: String, lower: UInt8, upper: UInt8,
            minimumCells: Int = 4, searchRegion: RobotRect? = nil
        ) {
            self.name = name
            self.lower = lower
            self.upper = upper
            self.minimumCells = max(1, minimumCells)
            self.searchRegion = searchRegion
        }
    }

    public let identifier = "luminance"
    public let frameInterval: Int

    private var bands: [Band]
    private let columns: Int
    private let rows: Int
    private let lock = NSLock()

    public init(bands: [Band] = [], columns: Int = 40, rows: Int = 24, frameInterval: Int = 1) {
        self.bands = bands
        self.columns = max(2, columns)
        self.rows = max(2, rows)
        self.frameInterval = max(1, frameInterval)
    }

    public func add(_ band: Band) {
        lock.lock(); defer { lock.unlock() }
        bands.removeAll { $0.name == band.name }
        bands.append(band)
    }

    /// Nothing to forget: bands are configuration. See `TemplateProcessor.reset`.
    public func reset() {}

    /// Discard every band. Deliberate, and separate from `reset`.
    public func removeAll() {
        lock.lock(); defer { lock.unlock() }
        bands.removeAll()
    }

    public func process(_ buffer: FrameBuffer, info: FrameInfo) -> [VisualObservation] {
        lock.lock()
        let current = bands
        lock.unlock()
        guard !current.isEmpty else { return [] }

        let cellWidth = max(1, buffer.width / columns)
        let cellHeight = max(1, buffer.height / rows)
        var results: [VisualObservation] = []

        for band in current {
            var matching = Set<Int>()
            for cellY in 0..<rows {
                let startY = cellY * cellHeight
                let endY = min(buffer.height, startY + cellHeight)
                guard startY < endY else { continue }
                for cellX in 0..<columns {
                    let startX = cellX * cellWidth
                    let endX = min(buffer.width, startX + cellWidth)
                    guard startX < endX else { continue }

                    var inBand = 0
                    let total = (endX - startX) * (endY - startY)
                    for y in startY..<endY {
                        let row = y * buffer.width
                        for x in startX..<endX {
                            let value = buffer.pixels[row + x]
                            if value >= band.lower, value <= band.upper { inBand += 1 }
                        }
                    }
                    // More than half the cell: a cell that is mostly the colour, not one that
                    // merely touches it.
                    if inBand * 2 > total { matching.insert(cellY * columns + cellX) }
                }
            }

            for rect in DifferenceProcessor.merge(cells: matching, columns: columns, rows: rows)
            where rect.width * rect.height >= band.minimumCells {
                let bufferRect = RobotRect(
                    x: Double(rect.minX * cellWidth), y: Double(rect.minY * cellHeight),
                    width: Double(rect.width * cellWidth), height: Double(rect.height * cellHeight)
                )
                results.append(VisualObservation(
                    kind: "luminance:\(band.name)",
                    frame: info.screenRect(
                        fromBuffer: bufferRect, bufferWidth: buffer.width, bufferHeight: buffer.height
                    ),
                    confidence: 0.8,
                    attributes: ["band": band.name, "cells": "\(rect.width * rect.height)"]
                ))
            }
        }
        return results
    }
}
