import Accelerate
import CoreVideo
import Foundation
import RobotKit

/// A frame reduced to the form analysis actually works on: small, single-channel, contiguous.
///
/// Every deterministic method here — differencing, template matching, blob finding — is a pass
/// over pixels, and the cost of a pass is set by how many there are. A 3456×2234 Retina window is
/// 7.7 million pixels; at 60 Hz that is 460 million pixel-visits a second before anything useful
/// has happened. The same window at 1/8 scale is 120,000 pixels, which is affordable and, for
/// "did this region change" and "where is the red thing", loses nothing that matters.
///
/// So the pipeline is: capture at native resolution (the capture engine gives us that anyway),
/// downscale once with vImage, and analyse the small buffer. Anything that genuinely needs
/// detail — reading text — goes back to the full-resolution image, and does so rarely.
public struct FrameBuffer: Sendable {

    public let width: Int
    public let height: Int
    /// Row-major, one byte per pixel, `height * width` long. Luminance.
    public let pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public subscript(x: Int, y: Int) -> UInt8 {
        pixels[y * width + x]
    }

    /// Mean luminance. Cheap, and a surprisingly good "has the whole scene changed" signal —
    /// a fade, a scene cut, a modal dimming the background.
    public var averageLuminance: Double {
        guard !pixels.isEmpty else { return 0 }
        var total = 0.0
        vDSP_meanvD(pixels.map(Double.init), 1, &total, vDSP_Length(pixels.count))
        return total
    }
}

/// Turns a captured pixel buffer into a `FrameBuffer`.
///
/// vImage rather than Core Graphics: converting and scaling through a `CGContext` allocates,
/// takes locks and goes through the colour-management machinery, none of which a per-frame path
/// can afford. vImage does the same work in a fixed-size scratch buffer with no allocation once
/// it is warm.
public final class FrameDownscaler: @unchecked Sendable {

    /// Longest edge of the analysis buffer, in pixels.
    ///
    /// 320 is the point where a UI-sized element is still several pixels across — enough to
    /// localise it to within a few points once scaled back up — and a full pass costs tens of
    /// microseconds rather than milliseconds.
    public let targetLongestEdge: Int

    private var scratch: [UInt8] = []
    private var scratchSize = 0
    private let lock = NSLock()

    public init(targetLongestEdge: Int = 320) {
        self.targetLongestEdge = max(32, targetLongestEdge)
    }

    /// A rectangle of the source buffer, in pixels.
    public struct PixelRect: Sendable, Hashable {
        public var x: Int
        public var y: Int
        public var width: Int
        public var height: Int

        public init(x: Int, y: Int, width: Int, height: Int) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    /// Convert a BGRA pixel buffer to a downscaled luminance buffer.
    ///
    /// - Parameter crop: look at only this part of the buffer. Cropping here rather than by
    ///   copying the pixel buffer costs nothing — it is an offset base pointer and a smaller
    ///   height and width — and it is what keeps a session scoped to the region it was granted:
    ///   ScreenCaptureKit has no region filter, so a region capture is a display capture, and
    ///   without this the analysis would see the whole screen.
    public func downscale(_ pixelBuffer: CVPixelBuffer, crop: PixelRect? = nil) -> FrameBuffer? {
        let bufferWidth = CVPixelBufferGetWidth(pixelBuffer)
        let bufferHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard bufferWidth > 0, bufferHeight > 0 else { return nil }

        var originX = 0
        var originY = 0
        var sourceWidth = bufferWidth
        var sourceHeight = bufferHeight
        if let crop {
            originX = max(0, min(crop.x, bufferWidth - 1))
            originY = max(0, min(crop.y, bufferHeight - 1))
            sourceWidth = max(1, min(crop.width, bufferWidth - originX))
            sourceHeight = max(1, min(crop.height, bufferHeight - originY))
        }

        let (targetWidth, targetHeight) = Self.targetSize(
            width: sourceWidth, height: sourceHeight, longestEdge: targetLongestEdge
        )

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        var source = vImage_Buffer(
            data: base.advanced(by: originY * rowBytes + originX * 4),
            height: vImagePixelCount(sourceHeight),
            width: vImagePixelCount(sourceWidth),
            rowBytes: rowBytes
        )

        lock.lock()
        defer { lock.unlock() }

        // Two steps: BGRA → luminance at full size, then scale. Scaling four channels and then
        // reducing would do four times the interpolation work for the same answer.
        let fullPlaneSize = sourceWidth * sourceHeight
        if scratchSize < fullPlaneSize {
            scratch = [UInt8](repeating: 0, count: fullPlaneSize)
            scratchSize = fullPlaneSize
        }

        var luminance = [UInt8](repeating: 0, count: targetWidth * targetHeight)

        let converted: vImage_Error = scratch.withUnsafeMutableBufferPointer { scratchPointer -> vImage_Error in
            var gray = vImage_Buffer(
                data: scratchPointer.baseAddress,
                height: vImagePixelCount(sourceHeight),
                width: vImagePixelCount(sourceWidth),
                rowBytes: sourceWidth
            )
            // Rec. 601 luma weights in Q4.12 fixed point, the form vImage wants. Order is BGRA.
            let divisor: Int32 = 0x1000
            let coefficients: [Int16] = [
                Int16(0.0722 * 4096), Int16(0.7152 * 4096), Int16(0.2126 * 4096), 0,
            ]
            let error = vImageMatrixMultiply_ARGB8888ToPlanar8(
                &source, &gray, coefficients, divisor, nil, 0, vImage_Flags(kvImageNoFlags)
            )
            guard error == kvImageNoError else { return error }

            return luminance.withUnsafeMutableBufferPointer { destinationPointer -> vImage_Error in
                var destination = vImage_Buffer(
                    data: destinationPointer.baseAddress,
                    height: vImagePixelCount(targetHeight),
                    width: vImagePixelCount(targetWidth),
                    rowBytes: targetWidth
                )
                return vImageScale_Planar8(&gray, &destination, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        guard converted == kvImageNoError else { return nil }

        return FrameBuffer(width: targetWidth, height: targetHeight, pixels: luminance)
    }

    /// Downscaled dimensions that preserve the aspect ratio.
    static func targetSize(width: Int, height: Int, longestEdge: Int) -> (width: Int, height: Int) {
        guard width > longestEdge || height > longestEdge else { return (width, height) }
        if width >= height {
            return (longestEdge, max(1, Int((Double(height) / Double(width)) * Double(longestEdge))))
        }
        return (max(1, Int((Double(width) / Double(height)) * Double(longestEdge))), longestEdge)
    }
}
