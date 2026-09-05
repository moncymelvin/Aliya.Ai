import AppKit
import Foundation
import Vision

/// Reads the text out of an image file, entirely on-device.
///
/// This is Apple's Vision text recognizer — the same engine behind Live Text in Preview and
/// Photos. No network, no API key, nothing leaves the machine: the photo you drop into Aliya is
/// read locally and thrown away. That is the whole point of doing it here rather than sending the
/// picture to a service — the robot can read a code, an address, a receipt, a screenshot, and act
/// on it without the image ever travelling anywhere.
enum ImageTextReader {

    struct Result: Sendable {
        let text: String
        let lineCount: Int
    }

    static func read(_ url: URL) async -> Result {
        guard let image = NSImage(contentsOf: url),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return Result(text: "", lineCount: 0) }
        return await read(cg)
    }

    static func read(_ cg: CGImage) async -> Result {
        await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, _ in
                let observations = (request.results as? [VNRecognizedTextObservation]) ?? []
                // Reading order. Vision's boundingBox origin is the bottom-left, so a higher midY
                // sits higher on the page: sort top→bottom, and left→right within the same line
                // (a small vertical tolerance groups words that share a line). Getting this wrong
                // is the classic way OCR text comes back scrambled.
                let lines = observations
                    .compactMap { observation -> (String, CGRect)? in
                        guard let string = observation.topCandidates(1).first?.string,
                              !string.isEmpty else { return nil }
                        return (string, observation.boundingBox)
                    }
                    .sorted { first, second in
                        if abs(first.1.midY - second.1.midY) > 0.02 { return first.1.midY > second.1.midY }
                        return first.1.minX < second.1.minX
                    }
                    .map(\.0)
                continuation.resume(returning: Result(text: lines.joined(separator: "\n"),
                                                       lineCount: lines.count))
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            try? handler.perform([request])
        }
    }
}
