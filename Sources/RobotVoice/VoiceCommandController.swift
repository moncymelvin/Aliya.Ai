import Foundation

/// Drives the microphone → text → (review) → dispatch pipeline for a UI, without knowing anything
/// about the UI or about what happens to the command after.
///
/// The architecture the specification asks for is a straight line —
///
///   mic → local speech-to-text → text command → (the user sees and can edit it) → wherever
///
/// — and this owns the left half of it. It never sends a command anywhere; it produces a
/// transcript and hands it back. Whether that transcript then goes to Claude Desktop, to a local
/// AIRobot task, or into an edit box is the caller's decision, made with the text in front of the
/// user. Voice is not coupled to Claude, and this is the seam that keeps it that way.
public actor VoiceCommandController {

    public enum State: Sendable, Equatable {
        case idle
        case listening
        /// A transcript is ready and, if review is on, waiting for the user to confirm or edit.
        case review(VoiceTranscript)
        case failed(String)
    }

    private let recognizer: any SpeechRecognizer
    /// When true, a finished transcript stops at `review` for the user to confirm before it is
    /// returned. A safety affordance: a misheard command is caught by eye before it is acted on.
    public let requiresReview: Bool

    private(set) public var state: State = .idle
    private var recognitionTask: Task<VoiceTranscript, any Error>?
    private var partialHandler: (@Sendable (VoiceTranscript) -> Void)?
    private var stateHandler: (@Sendable (State) -> Void)?

    public init(recognizer: any SpeechRecognizer, requiresReview: Bool = true) {
        self.recognizer = recognizer
        self.requiresReview = requiresReview
    }

    /// Observe live partial transcripts (the grey "what I'm hearing" text).
    public func onPartial(_ handler: @escaping @Sendable (VoiceTranscript) -> Void) {
        partialHandler = handler
    }

    /// Observe state changes, for a UI that shows listening / reviewing / failed.
    public func onStateChange(_ handler: @escaping @Sendable (State) -> Void) {
        stateHandler = handler
    }

    private func transition(to state: State) {
        self.state = state
        stateHandler?(state)
    }

    /// Whether the recogniser can run at all right now.
    public func isAvailable() async -> Bool { await recognizer.isAvailable() }

    public func requestAuthorization() async -> Bool { await recognizer.requestAuthorization() }

    /// Start listening. Returns the transcript when recognition finishes — but note that with
    /// `requiresReview`, the returned transcript is a *proposal*: it is the caller's job to show
    /// it and call `confirm` (or let the user edit and submit) before anything acts on it.
    public func startListening() async -> Result<VoiceTranscript, SpeechRecognizerError> {
        guard await recognizer.requestAuthorization() else {
            transition(to: .failed("Microphone or speech recognition is not authorized."))
            return .failure(.notAuthorized(detail: "authorization was declined"))
        }
        transition(to: .listening)

        let handler = partialHandler
        let task = Task { [recognizer] in
            try await recognizer.recognize(onPartial: handler)
        }
        recognitionTask = task

        do {
            let transcript = try await task.value
            recognitionTask = nil
            if transcript.isEmpty {
                transition(to: .failed("Nothing was heard."))
                return .failure(.noSpeechDetected)
            }
            transition(to: .review(transcript))
            return .success(transcript)
        } catch is CancellationError {
            recognitionTask = nil
            transition(to: .idle)
            return .failure(.failed(detail: "cancelled"))
        } catch let error as SpeechRecognizerError {
            recognitionTask = nil
            transition(to: .failed(error.description))
            return .failure(error)
        } catch {
            recognitionTask = nil
            transition(to: .failed("\(error)"))
            return .failure(.failed(detail: "\(error)"))
        }
    }

    /// End recording early — the user pressing the button again, or releasing push-to-talk. The
    /// in-flight recognition returns what it has.
    public func stopListening() async {
        await recognizer.stop()
    }

    /// Abandon recording entirely. Nothing is returned and the state goes back to idle.
    public func cancel() async {
        await recognizer.cancel()
        recognitionTask?.cancel()
        recognitionTask = nil
        transition(to: .idle)
    }

    /// Accept a reviewed (and possibly edited) transcript as the final command, and reset.
    ///
    /// This is the confirmation gate: the text the user actually approved, which may differ from
    /// what was heard. The controller returns it and forgets it; dispatching it is the caller's.
    public func confirm(_ edited: String? = nil) -> String? {
        defer { transition(to: .idle) }
        let text: String
        if let edited {
            text = edited
        } else if case .review(let transcript) = state {
            text = transcript.text
        } else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
