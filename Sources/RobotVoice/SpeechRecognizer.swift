import Foundation

/// A spoken command, once it is text.
public struct VoiceTranscript: Sendable, Hashable {
    public var text: String
    /// 0…1 where the recogniser offers it. Low confidence is a reason to show the transcript for
    /// editing before it is sent, not a reason to drop it.
    public var confidence: Double
    /// True while the recogniser still expects more speech. A UI shows a partial in grey.
    public var isFinal: Bool

    public init(text: String, confidence: Double = 1, isFinal: Bool = true) {
        self.text = text
        self.confidence = confidence
        self.isFinal = isFinal
    }

    public var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public enum SpeechRecognizerError: Error, CustomStringConvertible, Sendable {
    /// The user has not granted speech recognition, or the microphone.
    case notAuthorized(detail: String)
    /// No speech was heard, or none the recogniser could make into words.
    case noSpeechDetected
    case unavailable(detail: String)
    case failed(detail: String)

    public var description: String {
        switch self {
        case .notAuthorized(let detail): return "speech recognition is not authorized: \(detail)"
        case .noSpeechDetected: return "no speech was detected"
        case .unavailable(let detail): return "speech recognition is unavailable: \(detail)"
        case .failed(let detail): return "speech recognition failed: \(detail)"
        }
    }
}

/// Turns speech into text.
///
/// An abstraction with exactly one job, and a deliberate one: voice is not coupled to Claude, to
/// AIRobot, or to any particular recogniser. Apple's on-device recogniser implements it today; a
/// local speech model or an external provider could implement it tomorrow without a line changing
/// anywhere else. The contract is the important part —
///
///   - **transcribe audio into text, and stop.** A `SpeechRecognizer` does not decide what a
///     command means, does not send it anywhere, and does not act on it. That separation is what
///     keeps the pipeline honest: mic → text → (the user sees it) → wherever the user chose.
///
///   - **audio does not leave the machine** unless a specific future provider is explicitly
///     documented to send it. The default implementation is on-device.
public protocol SpeechRecognizer: Sendable {
    /// Whether this recogniser can run right now — authorized, available, on this OS.
    func isAvailable() async -> Bool

    /// Ask for permission if it has not been asked for. Returns whether it was granted.
    func requestAuthorization() async -> Bool

    /// Record from the microphone until `stop()` is called or speech ends, and return the final
    /// transcript. Partial transcripts arrive through `onPartial` as they are recognised, so a UI
    /// can show what is being heard.
    func recognize(onPartial: (@Sendable (VoiceTranscript) -> Void)?) async throws -> VoiceTranscript

    /// Stop an in-progress recognition early — the user pressing the button again, or releasing a
    /// push-to-talk key. The in-flight `recognize` returns with whatever it has.
    func stop() async

    /// Abandon an in-progress recognition entirely, returning nothing. Cancellation, not a result.
    func cancel() async
}
