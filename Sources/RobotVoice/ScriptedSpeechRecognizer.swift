import Foundation

/// A `SpeechRecognizer` that returns predetermined transcripts, for tests and for driving the UI
/// without a microphone.
///
/// The voice pipeline has to be testable without speaking into a real microphone on a CI machine
/// that has none, so the recogniser is an abstraction and this is the fake behind it. It also
/// models the failure modes the real one has — no speech, not authorized, an error mid-stream —
/// because those are the paths a UI most easily gets wrong.
public final class ScriptedSpeechRecognizer: SpeechRecognizer, @unchecked Sendable {

    public enum Outcome: Sendable {
        case transcript(String, confidence: Double)
        case noSpeech
        case notAuthorized
        case failure(String)
    }

    private let lock = NSLock()
    private var outcomes: [Outcome]
    private var authorized: Bool
    private var stopped = false
    private var cancelled = false
    /// Partials emitted before the final result, to exercise a UI's live-transcript path.
    private let partials: [String]

    public init(_ outcomes: [Outcome], authorized: Bool = true, partials: [String] = []) {
        self.outcomes = outcomes
        self.authorized = authorized
        self.partials = partials
    }

    public convenience init(saying text: String, confidence: Double = 0.95) {
        self.init([.transcript(text, confidence: confidence)])
    }

    public func isAvailable() async -> Bool { lock.withLock { authorized } }

    public func requestAuthorization() async -> Bool { lock.withLock { authorized } }

    public func recognize(
        onPartial: (@Sendable (VoiceTranscript) -> Void)?
    ) async throws -> VoiceTranscript {
        lock.withLock { stopped = false; cancelled = false }

        for partial in partials {
            if lock.withLock({ cancelled }) { throw CancellationError() }
            onPartial?(VoiceTranscript(text: partial, confidence: 0.5, isFinal: false))
            // Yield so a concurrent cancel() actually gets to run between partials, the way a real
            // recogniser leaves gaps between callbacks.
            await Task.yield()
        }

        let outcome: Outcome = lock.withLock {
            outcomes.isEmpty ? .noSpeech : outcomes.removeFirst()
        }
        if lock.withLock({ cancelled }) { throw CancellationError() }

        switch outcome {
        case .transcript(let text, let confidence):
            return VoiceTranscript(text: text, confidence: confidence, isFinal: true)
        case .noSpeech:
            throw SpeechRecognizerError.noSpeechDetected
        case .notAuthorized:
            throw SpeechRecognizerError.notAuthorized(detail: "test")
        case .failure(let detail):
            throw SpeechRecognizerError.failed(detail: detail)
        }
    }

    public func stop() async { lock.withLock { stopped = true } }
    public func cancel() async { lock.withLock { cancelled = true } }
}
