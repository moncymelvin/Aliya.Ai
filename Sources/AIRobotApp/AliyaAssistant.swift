import Foundation
import RobotEngine
import RobotKit
import RobotVoice

/// Aliya — the spoken face of the robot.
///
/// Aliya (അലിയ) is a Malayalam name — his name — and he is a persona, not a layer: he owns the
/// microphone, the voice, and a handful of deterministic flows, and everything he *does* goes
/// through the same `Robot` surface any other client uses. Say his name — he is always listening
/// when the toggle is on — give him a command, and he narrates what he is doing and says how it
/// went, in English (India) or Malayalam.
///
/// Two disciplines hold, both audible. He never acts without his name having been spoken
/// (`WakeWordListener` guarantees it), and he pauses his own ears while he talks, so he cannot
/// transcribe his own voice back as a command.
@MainActor
final class AliyaAssistant {

    private let robot: () -> Robot?
    private var voice: any SpeechSynthesizer
    private var phrases: AliyaPhrases
    private var listener: WakeWordListener?
    private let speakEnabled: () -> Bool

    /// UI observers.
    var onState: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?
    var onCommand: ((String) -> Void)?
    /// Live words while he is still hearing them — empty string when the utterance ends.
    var onHearing: ((String) -> Void)?
    /// Every finished utterance, whether or not it addressed him.
    var onHeard: ((String) -> Void)?

    init(
        robot: @escaping () -> Robot?,
        voice: any SpeechSynthesizer,
        language: AssistantLanguage = .indianEnglish,
        speakEnabled: @escaping () -> Bool
    ) {
        self.robot = robot
        self.voice = voice
        self.phrases = AliyaPhrases.phrases(for: language)
        self.speakEnabled = speakEnabled
    }

    /// Switch the language he replies in. The wake word hears both scripts regardless.
    func setLanguage(_ language: AssistantLanguage, voice: any SpeechSynthesizer) {
        self.voice = voice
        self.phrases = AliyaPhrases.phrases(for: language)
    }

    // MARK: - Speaking

    /// What he last said out loud, for telling his own echo apart from a person. Echo
    /// cancellation removes most of his voice from the microphone; this catches the rest.
    private var lastSpoken = ""
    private var lastSpokenAt = Date.distantPast

    /// Say something out loud (when speech is on) — with the ears kept OPEN. Echo cancellation
    /// subtracts his own voice from the microphone, so a person talking over him is heard, his
    /// speech stops (see the barge-in in `startListening`), and the conversation turns to them.
    /// After speaking he stays in conversation for a stretch: reply, and he acts on it without
    /// needing his name again.
    func say(_ text: String) async {
        onUtterance?(text)
        guard speakEnabled() else { return }
        lastSpoken = text
        lastSpokenAt = Date()
        await voice.speak(text)
        await listener?.armConversation()
    }

    /// Whether a heard utterance is just his own voice leaking back in.
    func isEcho(_ heard: String) -> Bool {
        guard Date().timeIntervalSince(lastSpokenAt) < 8 else { return false }
        let a = Self.normalized(heard)
        let b = Self.normalized(lastSpoken)
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a.contains(b) || b.contains(a)
    }

    private static func normalized(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == " "
        })
        .trimmingCharacters(in: .whitespaces)
    }

    func acknowledge(_ command: String) async { await say(phrases.okay(command)) }
    func reportDone(_ summary: String) async { await say(phrases.done(summary)) }
    func reportFailure(_ summary: String) async { await say(phrases.couldNotFinish(summary)) }

    // MARK: - The wake loop

    func startListening(recognizer: any SpeechRecognizer) {
        guard listener == nil else { return }
        let listener = WakeWordListener(recognizer: recognizer)
        self.listener = listener

        Task { [weak self] in
            await listener.onWake { [weak self] in
                guard let self else { return }
                await MainActor.run { self.onState?(self.phrases.yes) }
                await self.say(self.phrases.yes)
            }
            await listener.onCommand { [weak self] command in
                await MainActor.run { self?.onCommand?(command) }
            }
            await listener.onPartial { [weak self] text in
                Task { @MainActor in
                    guard let self else { return }
                    self.onHearing?(text)
                    // Barge-in: the instant a person starts talking, he stops. Their words
                    // matter more than the rest of his sentence — the ChatGPT-voice contract.
                    if !text.isEmpty {
                        let voice = self.voice
                        Task {
                            if await voice.isSpeaking { await voice.stopSpeaking() }
                        }
                    }
                }
            }
            await listener.onHeard { [weak self] text in
                Task { @MainActor in self?.onHeard?(text) }
            }
            await listener.onStateChange { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .listening: self?.onState?("Listening for “Aliya”")
                    case .awaitingCommand: self?.onState?("Listening — what should I do?")
                    case .paused: self?.onState?("Speaking…")
                    case .failed(let reason): self?.onState?("Voice unavailable: \(reason)")
                    case .stopped: self?.onState?("Not listening")
                    }
                }
            }
            await listener.run()
        }
    }

    func stopListening() {
        let listener = self.listener
        self.listener = nil
        Task { await listener?.stop() }
    }

    // MARK: - The YouTube flow

    /// Open YouTube in the browser, search, and play the first result that matches the query.
    ///
    /// Deterministic local code over the same public surface an external brain uses: open a URL,
    /// wait, read the accessibility tree, press a named link, verify. Narrated as it goes.
    func playOnYouTube(_ request: MediaCommand) async -> Bool {
        guard let robot = robot() else {
            await say(phrases.couldNotFinish("the robot isn't running yet"))
            return false
        }

        await say(phrases.openingYouTube(request.query))

        let escaped = request.query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
            ?? request.query
        let url = "https://www.youtube.com/results?search_query=\(escaped)"
        // `navigateBrowser`, not `openURL`. They look interchangeable and are not: `openURL` is
        // claimed by the tier-1 native executor, which hands the URL to macOS and opens it in
        // whichever Chrome is the default — while the page is read back through the browser
        // bridge, which may be driving a *different* Chrome entirely. Searching in one browser
        // and looking for the results in another finds nothing, every time. Navigating through
        // the adapter guarantees the browser it steers is the browser it then reads.
        let opened = await robot.perform(.navigateBrowser(url: url, tab: nil))
        guard opened.success else {
            await reportFailure(opened.error?.description ?? "the browser would not open")
            return false
        }

        // Results take a moment; wait for a link that shares a word with the query.
        let tokens = request.query.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count > 2 }
        // Read the results from the page's own DOM — not the accessibility tree, not a
        // screenshot. The DOM reliably carries every result link *with its real /watch?v= URL*,
        // and reading it does not depend on which window is frontmost. Then the robust move: do
        // not click the result at all — navigate straight to its URL. No coordinates, no
        // hardware click, no SPA click handler to fight.
        //
        // Poll the DOM until the *results* have rendered — the page's nav chrome appears at once
        // but the video links a beat later, and reading between the two is what made this look
        // like "nothing found" when the video was seconds from appearing.
        func matchingVideos(_ page: BrowserPageState) -> [DOMElement] {
            page.elements
                .filter { $0.tag == "a" && ($0.attributes["href"] ?? "").contains("/watch?v=") }
                .filter { element in
                    let label = element.text.lowercased()
                    guard label.count >= 6 else { return false }
                    return tokens.contains { label.contains($0) }
                }
                .sorted { $0.frame.minY < $1.frame.minY }
        }

        var candidates: [DOMElement] = []
        for _ in 0..<24 {
            if let page = try? await robot.browserPage(nil) {
                candidates = matchingVideos(page)
                if !candidates.isEmpty { break }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        guard let video = candidates.first,
              let watchURL = video.attributes["href"] else {
            await say(phrases.nothingFound)
            return false
        }

        await say(phrases.playing(video.text))
        let played = await robot.perform(.navigateBrowser(url: watchURL, tab: nil))
        guard played.success else {
            await reportFailure(played.error?.description ?? "the video would not open")
            return false
        }

        // Verify it actually landed on a watch page.
        if let after = try? await robot.browserPage(nil), !after.url.contains("watch?v=") {
            await reportFailure("the video would not open")
            return false
        }

        await reportDone("it's playing")
        return true
    }
}
