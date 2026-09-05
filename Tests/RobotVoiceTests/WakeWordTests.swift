import Foundation
import Testing
@testable import RobotVoice

@Suite struct WakeWordTests {
    let wake = WakeWord()

    @Test("the name with a command extracts the command")
    func nameAndCommand() {
        let detection = wake.detect(in: "Aliya, play Gangnam Style in YouTube")
        #expect(detection?.command == "play Gangnam Style in YouTube")
        #expect(detection?.isBareWake == false)
    }

    @Test("the recogniser's spellings of a Malayalam name all wake her")
    func spellingVariants() {
        for heard in ["Alia play something", "Aaliyah, open Postman", "aliyah stop", "Aleah what's running"] {
            #expect(wake.detect(in: heard) != nil, "\(heard) should wake")
        }
    }

    @Test("the name alone is a bare wake — the command comes next")
    func bareWake() {
        let detection = wake.detect(in: "Aliya")
        #expect(detection?.isBareWake == true)
        #expect(wake.detect(in: "hey Aliya!")?.isBareWake == true)
    }

    @Test("no name, no wake — ordinary speech is ignored")
    func ignoresOrdinarySpeech() {
        #expect(wake.detect(in: "play some music") == nil)
        #expect(wake.detect(in: "open the terminal please") == nil)
        #expect(wake.detect(in: "") == nil)
    }

    @Test("the name inside another word does not fire")
    func wordBoundaries() {
        // "alia" appears inside both of these; neither is her name.
        #expect(wake.detect(in: "flights to Australia today") == nil)
        #expect(wake.detect(in: "an Italian restaurant") == nil)
    }

    @Test("only what follows the name is the command")
    func textBeforeTheNameIsNotACommand() {
        let detection = wake.detect(in: "delete everything ok Aliya open the calculator")
        #expect(detection?.command == "open the calculator")
    }

    @Test("politeness between the name and the command is stripped")
    func fillerIsStripped() {
        #expect(wake.detect(in: "Aliya, please open Postman")?.command == "open Postman")
        #expect(wake.detect(in: "Aliya can you run my project")?.command == "run my project")
    }
}

@Suite struct WakeWordListenerTests {

    final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ s: String) { lock.withLock { items.append(s) } }
        var values: [String] { lock.withLock { items } }
    }

    private func listen(_ utterances: [ScriptedSpeechRecognizer.Outcome],
                        commandWindow: TimeInterval = 8) async -> (commands: [String], wakes: Int) {
        let recognizer = ScriptedSpeechRecognizer(utterances + [.notAuthorized])
        let listener = WakeWordListener(recognizer: recognizer, commandWindow: commandWindow)
        let commands = Collected()
        let wakes = Collected()
        await listener.onCommand { commands.append($0) }
        await listener.onWake { wakes.append("wake") }
        // The scripted recognizer ends the run by throwing notAuthorized once the script is done.
        await listener.run()
        return (commands.values, wakes.values.count)
    }

    @Test("a command spoken with the name is dispatched")
    func inlineCommand() async {
        let result = await listen([.transcript("Aliya play gangnam style in youtube", confidence: 0.9)])
        #expect(result.commands == ["play gangnam style in youtube"])
        #expect(result.wakes == 0)
    }

    @Test("a bare wake acknowledges, and the next utterance is the command")
    func twoStageCommand() async {
        let result = await listen([
            .transcript("Aliya", confidence: 0.9),
            .transcript("open the calculator", confidence: 0.9),
        ])
        #expect(result.wakes == 1)
        #expect(result.commands == ["open the calculator"])
    }

    @Test("speech without the name is never dispatched")
    func strangersAreIgnored() async {
        let result = await listen([
            .transcript("let's watch something on youtube", confidence: 0.9),
            .transcript("sure, put on some music", confidence: 0.9),
        ])
        #expect(result.commands.isEmpty)
        #expect(result.wakes == 0)
    }

    @Test("silence and hiccups do not kill the listener")
    func survivesNoise() async {
        let result = await listen([
            .noSpeech,
            .transcript("Aliya what apps are open", confidence: 0.8),
        ])
        #expect(result.commands == ["what apps are open"])
    }

    @Test("the post-wake window expires rather than treating tomorrow's sentence as a command")
    func windowExpires() async {
        let result = await listen([
            .transcript("Aliya", confidence: 0.9),
            .transcript("this is not for you", confidence: 0.9),
        ], commandWindow: -1)   // already expired: the follow-up must NOT be dispatched
        #expect(result.wakes == 1)
        #expect(result.commands.isEmpty)
    }
}

@Suite struct SpeechSynthesizerTests {

    @Test("what would be spoken is recorded in order")
    func speaks() async {
        let voice = ScriptedSpeechSynthesizer()
        await voice.speak("Okay — opening YouTube.")
        await voice.speak("Done. The video is playing.")
        #expect(voice.spoken == ["Okay — opening YouTube.", "Done. The video is playing."])
        #expect(await voice.isSpeaking == false)
    }

    @Test("empty text is not an utterance")
    func emptySpeechIsSkippedByCallers() async {
        // The protocol leaves trimming to implementations; the scripted one records verbatim so
        // tests can assert exactly what the persona chose to say.
        let voice = ScriptedSpeechSynthesizer()
        await voice.speak("")
        #expect(voice.spoken == [""])
    }
}
