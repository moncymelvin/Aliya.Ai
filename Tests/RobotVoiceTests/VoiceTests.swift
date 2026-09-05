import Foundation
import Testing
@testable import RobotVoice

@Suite struct SpeechRecognizerTests {

    @Test("a scripted transcript comes back as the recognised text")
    func transcribes() async throws {
        let recognizer = ScriptedSpeechRecognizer(saying: "Open Postman and execute the top API")
        let transcript = try await recognizer.recognize(onPartial: nil)
        #expect(transcript.text == "Open Postman and execute the top API")
        #expect(transcript.isFinal)
        #expect(!transcript.isEmpty)
    }

    @Test("partial transcripts are delivered before the final one")
    func partials() async throws {
        let seen = Collected()
        let recognizer = ScriptedSpeechRecognizer(
            [.transcript("open postman", confidence: 0.9)],
            partials: ["open", "open post"]
        )
        _ = try await recognizer.recognize { partial in seen.append(partial.text) }
        #expect(seen.values == ["open", "open post"])
    }

    @Test("no speech is a specific, catchable error")
    func noSpeech() async {
        let recognizer = ScriptedSpeechRecognizer([.noSpeech])
        await #expect(throws: SpeechRecognizerError.self) {
            _ = try await recognizer.recognize(onPartial: nil)
        }
    }

    @Test("a recogniser that is not authorized says so")
    func notAuthorized() async {
        let recognizer = ScriptedSpeechRecognizer([.transcript("x", confidence: 1)], authorized: false)
        #expect(await recognizer.isAvailable() == false)
        #expect(await recognizer.requestAuthorization() == false)
    }

    @Test("cancellation mid-recognition throws rather than returning a transcript")
    func cancellation() async {
        let recognizer = ScriptedSpeechRecognizer(
            [.transcript("x", confidence: 1)],
            partials: ["one", "two", "three"]
        )
        let cancelled = SpeechRecognizerTests.Collected()
        await #expect(throws: (any Error).self) {
            try await recognizer.recognize { partial in
                // Cancel the moment the first partial arrives; the next check aborts recognition.
                if cancelled.values.isEmpty {
                    cancelled.append(partial.text)
                    Task { await recognizer.cancel() }
                }
            }
        }
    }

    final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ value: String) { lock.withLock { storage.append(value) } }
        var values: [String] { lock.withLock { storage } }
    }
}

@Suite struct VoiceCommandControllerTests {

    @Test("a spoken command lands in review, then is confirmed as the final text")
    func reviewThenConfirm() async {
        let recognizer = ScriptedSpeechRecognizer(saying: "open VS Code and run my project")
        let controller = VoiceCommandController(recognizer: recognizer, requiresReview: true)

        let result = await controller.startListening()
        guard case .success(let transcript) = result else { Issue.record("expected a transcript"); return }
        #expect(transcript.text == "open VS Code and run my project")

        // Review is a gate: nothing is dispatched until the text is confirmed.
        let state = await controller.state
        #expect(state == .review(transcript))

        let command = await controller.confirm()
        #expect(command == "open VS Code and run my project")
        #expect(await controller.state == .idle)
    }

    @Test("the user can edit the transcript before confirming, and the edit wins")
    func editBeforeSending() async {
        let recognizer = ScriptedSpeechRecognizer(saying: "open poseman and run the top api")
        let controller = VoiceCommandController(recognizer: recognizer)
        _ = await controller.startListening()

        // A misheard word, corrected by the user before it is sent.
        let command = await controller.confirm("open Postman and run the top API")
        #expect(command == "open Postman and run the top API")
    }

    @Test("nothing heard becomes a failed state, not an empty command")
    func nothingHeard() async {
        let recognizer = ScriptedSpeechRecognizer([.noSpeech])
        let controller = VoiceCommandController(recognizer: recognizer)
        let result = await controller.startListening()
        guard case .failure = result else { Issue.record("expected a failure"); return }
        if case .failed = await controller.state {} else { Issue.record("expected a failed state") }
    }

    @Test("an unauthorized recognizer fails before listening")
    func unauthorized() async {
        let recognizer = ScriptedSpeechRecognizer([.transcript("x", confidence: 1)], authorized: false)
        let controller = VoiceCommandController(recognizer: recognizer)
        let result = await controller.startListening()
        guard case .failure(let error) = result, case .notAuthorized = error else {
            Issue.record("expected notAuthorized"); return
        }
    }

    @Test("confirming an empty transcript yields no command")
    func emptyIsNoCommand() async {
        let recognizer = ScriptedSpeechRecognizer(saying: "   ")
        let controller = VoiceCommandController(recognizer: recognizer)
        _ = await controller.startListening()
        // A whitespace-only transcript is treated as nothing heard.
        #expect(await controller.confirm() == nil)
    }

    @Test("state changes are reported to an observer, in order")
    func stateStream() async {
        let states = SpeechRecognizerTests.Collected()
        let recognizer = ScriptedSpeechRecognizer(saying: "launch the iOS simulator and test onboarding")
        let controller = VoiceCommandController(recognizer: recognizer)
        await controller.onStateChange { state in
            switch state {
            case .idle: states.append("idle")
            case .listening: states.append("listening")
            case .review: states.append("review")
            case .failed: states.append("failed")
            }
        }
        _ = await controller.startListening()
        _ = await controller.confirm()
        #expect(states.values == ["listening", "review", "idle"])
    }
}
