import Foundation

/// Listens continuously for the assistant's name, and hands over the command that follows it.
///
/// The loop: recognise an utterance → if it contains the name, either dispatch the command that
/// came with it ("Aliya, play something") or acknowledge and treat the *next* utterance as the
/// command ("Aliya" … pause … "play something"). Everything is local — the recogniser is the
/// on-device one — and nothing is ever dispatched without the name having been spoken first.
///
/// It can be paused, and the owner is expected to pause it while the assistant is speaking:
/// a microphone that transcribes the assistant's own voice back at her is a feedback loop.
public actor WakeWordListener {

    public enum State: Sendable, Equatable {
        case stopped
        case listening
        /// The name was heard alone; the next utterance (within the window) is the command.
        case awaitingCommand
        case paused
        case failed(String)
    }

    private let recognizer: any SpeechRecognizer
    private let wakeWord: WakeWord
    /// How long after a bare "Aliya" the next utterance still counts as the command.
    private let commandWindow: TimeInterval

    private(set) public var state: State = .stopped
    private var running = false
    private var paused = false
    private var awaitingCommandUntil: Date?

    private var onWakeHandler: (@Sendable () async -> Void)?
    private var onCommandHandler: (@Sendable (String) async -> Void)?
    private var onStateHandler: (@Sendable (State) -> Void)?
    private var onPartialHandler: (@Sendable (String) -> Void)?
    private var onHeardHandler: (@Sendable (String) -> Void)?

    public init(
        recognizer: any SpeechRecognizer,
        wakeWord: WakeWord = WakeWord(),
        commandWindow: TimeInterval = 8
    ) {
        self.recognizer = recognizer
        self.wakeWord = wakeWord
        self.commandWindow = commandWindow
    }

    /// The name alone was heard — say "yes?" and wait.
    public func onWake(_ handler: @escaping @Sendable () async -> Void) { onWakeHandler = handler }
    /// A command arrived, with the name or inside the post-wake window.
    public func onCommand(_ handler: @escaping @Sendable (String) async -> Void) { onCommandHandler = handler }
    public func onStateChange(_ handler: @escaping @Sendable (State) -> Void) { onStateHandler = handler }
    /// Words as they are being heard, before the utterance is final — the UI's live caption.
    public func onPartial(_ handler: @escaping @Sendable (String) -> Void) { onPartialHandler = handler }
    /// Every finished utterance, wake word or not. A listener that silently discards what it
    /// heard is indistinguishable from one that heard nothing — the UI needs the difference.
    public func onHeard(_ handler: @escaping @Sendable (String) -> Void) { onHeardHandler = handler }

    private func transition(_ new: State) {
        state = new
        onStateHandler?(new)
    }

    /// Run until `stop()`. Returns when stopped; errors restart the loop rather than ending it,
    /// because a listener that dies on the first cough is not a listener.
    public func run() async {
        guard !running else { return }
        guard await recognizer.requestAuthorization() else {
            transition(.failed("microphone or speech recognition is not authorized"))
            return
        }
        running = true
        transition(.listening)

        while running {
            if paused {
                try? await Task.sleep(nanoseconds: 120_000_000)
                continue
            }
            do {
                let partial = onPartialHandler
                var wrapped: (@Sendable (VoiceTranscript) -> Void)?
                if let partial { wrapped = { transcript in partial(transcript.text) } }
                let transcript = try await recognizer.recognize(onPartial: wrapped)
                partial?("")   // the utterance is final; clear the live caption
                onHeardHandler?(transcript.text)
                await handle(transcript.text)
            } catch is CancellationError {
                onPartialHandler?("")
                continue          // pause/stop cancelled the recognition; the flags decide.
            } catch let error as SpeechRecognizerError {
                onPartialHandler?("")
                switch error {
                case .noSpeechDetected:
                    continue      // silence is the normal case for an always-on listener
                case .notAuthorized:
                    transition(.failed(error.description))
                    running = false
                default:
                    // A transient recogniser hiccup; breathe and go again.
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            } catch {
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        transition(.stopped)
    }

    private func handle(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Inside the post-wake window, the whole utterance is the command — the name was
        // already spoken.
        if let until = awaitingCommandUntil {
            awaitingCommandUntil = nil
            if Date() <= until {
                transition(.listening)
                await onCommandHandler?(trimmed)
                return
            }
            transition(.listening)
        }

        guard let detection = wakeWord.detect(in: trimmed) else { return }

        if detection.isBareWake {
            awaitingCommandUntil = Date().addingTimeInterval(commandWindow)
            transition(.awaitingCommand)
            await onWakeHandler?()
        } else {
            await onCommandHandler?(detection.command)
        }
    }

    /// Enter (or extend) conversation mode: for the next stretch, an utterance is a command
    /// without the name. Called after each of the assistant's replies, so an exchange flows —
    /// "Aliya" once, then back and forth like a conversation, not a series of summonings.
    public func armConversation(for seconds: TimeInterval = 12) {
        guard running else { return }
        awaitingCommandUntil = Date().addingTimeInterval(seconds)
        if !paused { transition(.awaitingCommand) }
    }

    /// Pause while the assistant speaks, so she does not transcribe herself.
    public func pause() async {
        guard running, !paused else { return }
        paused = true
        transition(.paused)
        await recognizer.cancel()
    }

    public func resume() {
        guard running, paused else { return }
        paused = false
        transition(awaitingCommandUntil != nil ? .awaitingCommand : .listening)
    }

    public func stop() async {
        running = false
        paused = false
        await recognizer.cancel()
    }
}
