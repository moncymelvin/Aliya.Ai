import CoreGraphics
import Foundation
import RobotKit
import Vision

/// Reads text out of pixels, locally.
///
/// Apple's Vision framework, on this machine, with no network involved — which is the point.
/// The alternative every other agent reaches for is to send the frame to a hosted model, and
/// that is exactly what this product is built not to do: it is slow, it costs money per look,
/// and it means the user's screen leaves their computer to answer a question their computer can
/// already answer.
///
/// The output is normalised into the robot's own coordinate space here, once. Vision reports
/// normalised, bottom-left-origin rectangles; the rest of the robot works in points with a
/// top-left origin. Doing that conversion anywhere else — or twice — is the classic way an OCR
/// pipeline ends up clicking somewhere plausible and wrong.
public struct OCREngine: Sendable {

    public struct Configuration: Sendable {
        /// `accurate` is roughly three times slower than `fast` and markedly better on UI text,
        /// which is small, anti-aliased and often on a coloured background. The robot is reading
        /// a screen, not a document scan, so it takes the slower one.
        public var usesAccurateRecognition: Bool
        /// Below this, a reading is not worth acting on.
        public var minimumConfidence: Double
        /// Language hints. Empty lets Vision decide.
        public var languages: [String]
        /// Vision's own dictionary correction. Off: UI text is full of product names, paths and
        /// identifiers that a language model will happily "correct" into something else.
        public var usesLanguageCorrection: Bool
        /// Ignore text smaller than this fraction of the image height. Filters out watermarks and
        /// one-pixel artefacts without discarding real labels.
        public var minimumTextHeight: Float

        public init(
            usesAccurateRecognition: Bool = true,
            minimumConfidence: Double = 0.3,
            languages: [String] = [],
            usesLanguageCorrection: Bool = false,
            minimumTextHeight: Float = 0
        ) {
            self.usesAccurateRecognition = usesAccurateRecognition
            self.minimumConfidence = minimumConfidence
            self.languages = languages
            self.usesLanguageCorrection = usesLanguageCorrection
            self.minimumTextHeight = minimumTextHeight
        }

        /// Half the latency, meaningfully worse on small UI text. For a realtime loop where a
        /// missed word costs one frame rather than one action.
        public static let fast = Configuration(usesAccurateRecognition: false, minimumConfidence: 0.4)
    }

    private let configuration: Configuration
    private let logger: RobotLogger

    public init(configuration: Configuration = Configuration(), logger: RobotLogger = .disabled) {
        self.configuration = configuration
        self.logger = logger
    }

    /// Recognise text in a captured frame, in global screen coordinates.
    public func recognize(
        _ frame: ScreenCapturer.Frame,
        windowID: WindowID? = nil,
        applicationID: ApplicationID? = nil
    ) throws -> [RobotKit.TextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = configuration.usesAccurateRecognition ? .accurate : .fast
        request.usesLanguageCorrection = configuration.usesLanguageCorrection
        request.minimumTextHeight = configuration.minimumTextHeight
        if !configuration.languages.isEmpty {
            request.recognitionLanguages = configuration.languages
        }

        let handler = VNImageRequestHandler(cgImage: frame.image, options: [:])
        try handler.perform([request])

        guard let results = request.results else { return [] }
        let timestamp = frame.timestamp

        // Qualified: Vision has a type of the same name, and an unqualified reference here picks
        // whichever the compiler saw last.
        return results.compactMap { observation -> RobotKit.TextObservation? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let confidence = Double(candidate.confidence)
            guard confidence >= configuration.minimumConfidence else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }

            return RobotKit.TextObservation(
                text: text,
                frame: Self.screenRect(of: observation.boundingBox, in: frame),
                confidence: confidence,
                timestamp: timestamp,
                windowID: windowID,
                applicationID: applicationID
            )
        }
    }

    /// Convert one Vision bounding box into global screen coordinates.
    ///
    /// Vision reports a *normalised* rectangle with its origin at the bottom left of the image.
    /// The robot works in points with the origin at the top left of the primary display. Three
    /// things have to happen and all three are easy to get subtly wrong: flip the vertical axis,
    /// scale out of normalised units into the captured region's size, and offset by where that
    /// region sits on screen.
    static func screenRect(of boundingBox: CGRect, in frame: ScreenCapturer.Frame) -> RobotRect {
        let region = frame.region
        let width = boundingBox.width * region.size.width
        let height = boundingBox.height * region.size.height
        let x = region.minX + boundingBox.minX * region.size.width
        // `1 - maxY` rather than `1 - minY`: flipping the axis turns the box's *top* into what
        // was its bottom, and using the wrong edge shifts every result by its own height.
        let y = region.minY + (1 - boundingBox.maxY) * region.size.height
        return RobotRect(x: x, y: y, width: width, height: height)
    }
}
