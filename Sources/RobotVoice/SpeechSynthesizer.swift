import Foundation

/// Speaks text out loud.
///
/// The counterpart of `SpeechRecognizer`, with the same discipline: one job, no coupling. A
/// synthesizer turns a sentence into audio on this machine and knows nothing about what the
/// sentence means, who decided to say it, or what the robot is doing. The assistant persona
/// lives above this; the voice is replaceable below it.
public protocol SpeechSynthesizer: Sendable {
    /// Speak, and return when the utterance has finished (or was interrupted).
    func speak(_ text: String) async
    /// Stop mid-sentence. The in-flight `speak` returns.
    func stopSpeaking() async
    var isSpeaking: Bool { get async }
}

/// Records what would have been said, for tests and for a machine with no audio output.
public final class ScriptedSpeechSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    private let lock = NSLock()
    private var utterances: [String] = []
    private var speaking = false

    public init() {}

    public var spoken: [String] { lock.withLock { utterances } }

    public func speak(_ text: String) async {
        lock.withLock { utterances.append(text); speaking = true }
        await Task.yield()
        lock.withLock { speaking = false }
    }

    public func stopSpeaking() async { lock.withLock { speaking = false } }

    public var isSpeaking: Bool { get async { lock.withLock { speaking } } }
}

#if canImport(AVFoundation)
import AVFoundation

/// Apple's on-device synthesizer.
///
/// Audio is generated locally; nothing leaves the machine. The voice prefers a *male* Indian
/// one — Aliya (അലിയ) is a man's name in Malayalam, and on this platform en-IN's male voice is
/// "Rishi" — falling back to whatever the language offers, then to the system default. Malayalam
/// output works when the user has installed a Malayalam voice in System Settings ▸ Spoken
/// Content; `voiceAvailable` is how a UI finds out rather than guessing.
public final class AppleSpeechSynthesizer: NSObject, SpeechSynthesizer, AVSpeechSynthesizerDelegate, @unchecked Sendable {

    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private let voice: AVSpeechSynthesisVoice?

    /// The best voice for a language: male first, then any voice of that language, then nil.
    public static func bestVoice(language: String) -> AVSpeechSynthesisVoice? {
        let candidates = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.lowercased() == language.lowercased() }
        return candidates.first { $0.gender == .male } ?? candidates.first
    }

    /// Whether this machine can speak the language at all.
    public static func voiceAvailable(language: String) -> Bool {
        bestVoice(language: language) != nil
    }

    public init(language: String = "en-IN") {
        self.voice = Self.bestVoice(language: language)
            ?? Self.bestVoice(language: "en-IN")
            ?? AVSpeechSynthesisVoice(language: "en-US")
        super.init()
        synthesizer.delegate = self
    }

    public func speak(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // One utterance at a time: a new sentence interrupts the old one rather than queueing
        // behind it, because a narrator that is three steps behind the robot is worse than one
        // that skips a line.
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.withLock {
                self.continuation?.resume()   // a superseded utterance unblocks its caller
                self.continuation = continuation
            }
            let utterance = AVSpeechUtterance(string: trimmed)
            utterance.voice = voice
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate
            synthesizer.speak(utterance)
        }
    }

    public func stopSpeaking() async {
        synthesizer.stopSpeaking(at: .immediate)
    }

    public var isSpeaking: Bool { get async { synthesizer.isSpeaking } }

    private func finish() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume()
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finish()
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finish()
    }
}
#endif
