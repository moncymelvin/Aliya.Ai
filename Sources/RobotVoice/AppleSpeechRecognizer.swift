#if canImport(Speech)
import AVFoundation
import Foundation
import Speech

/// On-device speech recognition through Apple's `SFSpeechRecognizer`.
///
/// The default `SpeechRecognizer`, and it is deliberately the on-device path: `requiresOnDeviceRecognition`
/// is set, so audio is transcribed locally and never sent to Apple's servers. That is the whole
/// point of the abstraction's promise that audio does not leave the machine — the promise is kept
/// here, in the one implementation that touches a real microphone.
///
/// It needs two authorizations, both requested lazily: speech recognition (`SFSpeechRecognizer`)
/// and the microphone (`AVAudioSession`/`AVCaptureDevice`). Without either, it reports itself
/// unavailable rather than failing mid-recording.
public final class AppleSpeechRecognizer: SpeechRecognizer, @unchecked Sendable {

    private let lock = NSLock()
    private let recognizer: SFSpeechRecognizer?
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var continuation: CheckedContinuation<VoiceTranscript, any Error>?
    private var latest = VoiceTranscript(text: "", confidence: 0, isFinal: false)

    public init(locale: Locale = Locale(identifier: "en-IN")) {
        self.recognizer = SFSpeechRecognizer(locale: locale)
    }

    /// Whether this machine can recognise the locale *on device*. The promise this module makes
    /// — audio never leaves the Mac — means server-only locales count as unsupported, and a UI
    /// should say so rather than silently switching to a network recogniser.
    public static func supportsOnDevice(locale identifier: String) -> Bool {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: identifier)) else {
            return false
        }
        return recognizer.supportsOnDeviceRecognition
    }

    public func isAvailable() async -> Bool {
        guard let recognizer, recognizer.isAvailable else { return false }
        return SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    public func requestAuthorization() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.authorizationStatus() == .notDetermined
                ? SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
                : continuation.resume(returning: SFSpeechRecognizer.authorizationStatus())
        }
        guard speech == .authorized else { return false }

        // The microphone, separately.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { continuation.resume(returning: $0) }
            }
        default:
            return false
        }
    }

    public func recognize(
        onPartial: (@Sendable (VoiceTranscript) -> Void)?
    ) async throws -> VoiceTranscript {
        guard let recognizer, recognizer.isAvailable else {
            throw SpeechRecognizerError.unavailable(detail: "no on-device recognizer for this locale")
        }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw SpeechRecognizerError.notAuthorized(detail: "speech recognition not granted")
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            // The promise the abstraction makes: transcription happens on the device.
            request.requiresOnDeviceRecognition = true
            lock.withLock { self.request = request }

            let input = audioEngine.inputNode
            // Echo cancellation, so the microphone can stay open while the assistant speaks.
            try? input.setVoiceProcessingEnabled(true)
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }

            audioEngine.prepare()
            do {
                try audioEngine.start()
            } catch {
                finish(.failure(SpeechRecognizerError.failed(detail: "audio engine: \(error)")))
                return
            }

            let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                guard let self else { return }
                if let result {
                    let best = result.bestTranscription
                    let confidence = best.segments.isEmpty
                        ? 0.0
                        : best.segments.map { Double($0.confidence) }.reduce(0, +) / Double(best.segments.count)
                    let transcript = VoiceTranscript(
                        text: best.formattedString,
                        confidence: confidence,
                        isFinal: result.isFinal
                    )
                    self.lock.withLock { self.latest = transcript }
                    if result.isFinal {
                        self.finish(.success(transcript))
                    } else {
                        onPartial?(transcript)
                    }
                }
                if let error {
                    // An error after we already have words is an end-of-speech, not a failure.
                    let latest = self.lock.withLock { self.latest }
                    if latest.isEmpty {
                        // Apple reports a silent request as an *error* — kAFAssistantErrorDomain
                        // 1110 ("No speech detected"), and 203 ("Retry") for one it could not
                        // make words from. For an always-on listener silence is the normal case,
                        // so both map to `noSpeechDetected`, which callers treat as quiet air
                        // rather than something worth alarming anyone about.
                        let ns = error as NSError
                        if ns.domain == "kAFAssistantErrorDomain", ns.code == 1110 || ns.code == 203 {
                            self.finish(.failure(SpeechRecognizerError.noSpeechDetected))
                        } else {
                            self.finish(.failure(SpeechRecognizerError.failed(detail: "\(error)")))
                        }
                    } else {
                        self.finish(.success(VoiceTranscript(text: latest.text, confidence: latest.confidence, isFinal: true)))
                    }
                }
            }
            lock.withLock { self.task = task }
        }
    }

    public func stop() async {
        lock.withLock { request?.endAudio() }
        teardownAudio()
    }

    public func cancel() async {
        lock.withLock { task?.cancel() }
        teardownAudio()
        finish(.failure(CancellationError()))
    }

    private func teardownAudio() {
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
    }

    private func finish(_ outcome: Result<VoiceTranscript, any Error>) {
        let waiting: CheckedContinuation<VoiceTranscript, any Error>? = lock.withLock {
            defer { continuation = nil; request = nil; task = nil }
            return continuation
        }
        teardownAudio()
        switch outcome {
        case .success(let value): waiting?.resume(returning: value)
        case .failure(let error): waiting?.resume(throwing: error)
        }
    }
}
#endif
