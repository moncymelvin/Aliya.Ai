#if canImport(AVFoundation)
import AVFoundation
import Foundation

/// Malayalam (and any Whisper language) heard locally, through whisper.cpp.
///
/// macOS has no Malayalam speech recogniser — not in `SFSpeechRecognizer`, not in macOS 26's
/// `SpeechTranscriber` (30 locales, none Indic). Whisper does: a multilingual open model that
/// runs entirely on this machine through the `whisper-cli` binary and a locally stored model
/// file. The module's promise is kept — audio never leaves the Mac; the "server" is a local
/// process the robot spawns per utterance.
///
/// Whisper is batch, not streaming, so the shape differs from Apple's recogniser: this listens
/// with its own voice-activity gate (start on speech, stop on ~a second of quiet), then
/// transcribes the captured clip in one pass. Partials therefore cannot be real words — a single
/// "…" partial is emitted when speech starts, which is enough for a UI to show that he is
/// hearing something.
public final class WhisperSpeechRecognizer: SpeechRecognizer, @unchecked Sendable {

    private let binary: URL
    private let model: URL
    private let language: String

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var stopRequested = false

    // No fixed thresholds: a quiet morning reads ~0.003 RMS ambient and a noisy afternoon 0.03,
    // and a gate tuned for one is deaf or hyperactive in the other. The capture tracks a rolling
    // noise floor instead — fast to fall, slow to rise, so speech does not teach itself into the
    // floor — and opens/closes relative to it. The floor survives across captures.
    private var noiseFloor: Float = 0.005
    private let maxUtteranceSeconds: Double = 10
    private let openingWindowSeconds: Double = 6
    private let closingSilenceSeconds: Double = 0.9

    public init(binary: URL, model: URL, language: String) {
        self.binary = binary
        self.model = model
        self.language = language
    }

    /// The standard install, if this machine has it: Homebrew's `whisper-cli` plus a multilingual
    /// model in the robot's own models directory. Nil when either half is missing — the caller
    /// falls back and says so, never pretends.
    public static func standard(language: String) -> WhisperSpeechRecognizer? {
        let binaries = ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
        guard let binary = binaries.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }
        let modelsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIRobot/models")
        // Better models first. large-v3-turbo leads: near-flagship accuracy at a fraction of the
        // latency — the quantized build loses almost nothing and loads far faster.
        for name in ["ggml-large-v3-turbo-q5_0.bin", "ggml-large-v3-turbo.bin",
                     "ggml-medium.bin", "ggml-small.bin", "ggml-base.bin"] {
            let model = modelsDir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: model.path) {
                return WhisperSpeechRecognizer(
                    binary: URL(fileURLWithPath: binary), model: model, language: language)
            }
        }
        return nil
    }

    public func isAvailable() async -> Bool {
        FileManager.default.isExecutableFile(atPath: binary.path)
            && FileManager.default.fileExists(atPath: model.path)
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    public func requestAuthorization() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { continuation.resume(returning: $0) }
            }
        default: return false
        }
    }

    public func recognize(
        onPartial: (@Sendable (VoiceTranscript) -> Void)?
    ) async throws -> VoiceTranscript {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw SpeechRecognizerError.notAuthorized(detail: "microphone not granted")
        }
        lock.withLock { stopRequested = false }

        var samples = try await captureUtterance(onSpeechStart: {
            onPartial?(VoiceTranscript(text: "…", confidence: 0, isFinal: false))
        })
        guard !samples.isEmpty else { throw SpeechRecognizerError.noSpeechDetected }

        // A microphone across the room records at a fraction of full scale, and Whisper's
        // accuracy falls off a cliff on quiet audio. Normalize to ~90% peak (gain capped so a
        // near-silent capture is not amplified into a wall of noise).
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        if peak > 0.01, peak < 0.9 {
            let gain = min(0.9 / peak, 20)
            samples = samples.map { $0 * gain }
        }

        let text = try await transcribe(samples)
        Self.debugNote("TRANSCRIPT: \"\(text)\" (\(samples.count / 16000)s of audio)")
        guard !text.isEmpty else { throw SpeechRecognizerError.noSpeechDetected }
        return VoiceTranscript(text: text, confidence: 0.8, isFinal: true)
    }

    public func stop() async {
        lock.withLock { stopRequested = true }
    }

    /// One line into the voice-debug log, only while the flag file exists.
    static func debugNote(_ message: String) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIRobot")
        guard FileManager.default.fileExists(atPath: support.appendingPathComponent("voice-debug").path),
              let data = "\(Date()) \(message)\n".data(using: .utf8) else { return }
        let url = support.appendingPathComponent("voice-debug.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    public func cancel() async {
        lock.withLock { stopRequested = true }
        teardown()
    }

    // MARK: - Capture

    /// Record one utterance at 16kHz mono: wait (bounded) for speech, then collect until the
    /// closing silence. Returns empty when the window passed with nothing said.
    private func captureUtterance(onSpeechStart: @escaping @Sendable () -> Void) async throws -> [Float] {
        let engine = AVAudioEngine()
        lock.withLock { self.engine = engine }
        defer { teardown() }

        let input = engine.inputNode
        // Apple's voice-processing unit: acoustic echo cancellation against the device's own
        // output. With it, the microphone stays open *while he speaks* — his voice is subtracted
        // from what the mic hears, which is what makes interrupting him mid-sentence possible.
        try? input.setVoiceProcessingEnabled(true)
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0,
              let outFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw SpeechRecognizerError.unavailable(detail: "no usable audio input")
        }

        // All state the tap touches lives in one locked box: the tap runs on the audio thread,
        // the continuation resumes wherever, and Swift 6 rightly refuses bare captured vars.
        let state = CaptureState(initialFloor: lock.withLock { noiseFloor })
        defer { lock.withLock { noiseFloor = state.floorNow() } }

        // Ground-truth debugging, off unless the flag file exists: every ~second, one line of
        // real microphone levels. "It hears nothing" arguments end at this file.
        let debugLog: URL? = {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AIRobot")
            guard FileManager.default.fileExists(atPath: support.appendingPathComponent("voice-debug").path) else {
                return nil
            }
            return support.appendingPathComponent("voice-debug.log")
        }()

        return try await withCheckedThrowingContinuation { continuation in
            let finishOnce: @Sendable (Result<[Float], any Error>) -> Void = { result in
                guard state.markFinished() else { return }
                continuation.resume(with: result)
            }

            let maxSeconds = self.maxUtteranceSeconds
            let openingWindow = self.openingWindowSeconds
            let closingSilence = self.closingSilenceSeconds
            let stopFlag = { [lock] in lock.withLock { self.stopRequested } }

            input.installTap(onBus: 0, bufferSize: 2048, format: inFormat) { buffer, _ in
                let frames = AVAudioFrameCount(outFormat.sampleRate * Double(buffer.frameLength) / inFormat.sampleRate + 32)
                guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: frames) else { return }
                var fed = false
                converter.convert(to: out, error: nil) { _, status in
                    if fed { status.pointee = .noDataNow; return nil }
                    fed = true; status.pointee = .haveData; return buffer
                }
                guard let channel = out.floatChannelData?[0], out.frameLength > 0 else { return }
                let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
                let seconds = Double(out.frameLength) / outFormat.sampleRate
                let rms = sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(chunk.count))

                if let debugLog { state.debugTick(rms: rms, seconds: seconds, to: debugLog) }
                let verdict = state.ingest(
                    chunk: chunk, seconds: seconds, rms: rms, externallyStopped: stopFlag(),
                    maxSeconds: maxSeconds, openingWindow: openingWindow, closingSilence: closingSilence)
                if verdict.announceSpeech { onSpeechStart() }
                if verdict.done { finishOnce(.success(state.takeResult())) }
            }

            engine.prepare()
            do {
                try engine.start()
            } catch {
                finishOnce(.failure(SpeechRecognizerError.failed(detail: "audio engine: \(error)")))
            }
        }
    }

    /// The one place the capture's mutable state lives; every access goes through its lock.
    private final class CaptureState: @unchecked Sendable {
        private let lock = NSLock()
        private var collected: [Float] = []
        private var speechStarted = false
        private var announcedSpeech = false
        private var trailingSilence = 0.0
        private var elapsed = 0.0
        private var finished = false
        /// The last ~half second of audio from *before* the trigger. Speech opens the gate on
        /// its own volume, which means the gate opens mid-word — without this, the leading
        /// syllable of the wake word is simply gone and Whisper hallucinates on the stump.
        private var preroll: [Float] = []
        private let prerollLimit = 8000   // 0.5s at 16kHz

        struct Verdict { let done: Bool; let announceSpeech: Bool }

        private var noiseFloor: Float

        init(initialFloor: Float) {
            noiseFloor = max(0.001, initialFloor)
        }

        func floorNow() -> Float { lock.withLock { noiseFloor } }

        func ingest(
            chunk: [Float], seconds: Double, rms: Float, externallyStopped: Bool,
            maxSeconds: Double, openingWindow: Double, closingSilence: Double
        ) -> Verdict {
            lock.withLock {
                if externallyStopped { return Verdict(done: true, announceSpeech: false) }
                elapsed += seconds

                // The room, learned live: the floor falls to any quieter moment immediately and
                // climbs toward louder ones only slowly, so speech never becomes "background".
                if rms < noiseFloor {
                    noiseFloor = rms
                } else {
                    noiseFloor += (rms - noiseFloor) * 0.02
                }
                let speechRMS = max(0.010, noiseFloor * 3.5)
                let silenceRMS = max(0.006, noiseFloor * 2.2)

                if speechStarted {
                    collected.append(contentsOf: chunk)
                    trailingSilence = rms < silenceRMS ? trailingSilence + seconds : 0
                    let done = trailingSilence >= closingSilence
                        || Double(collected.count) / 16000.0 >= maxSeconds
                    return Verdict(done: done, announceSpeech: false)
                }
                if rms >= speechRMS {
                    speechStarted = true
                    collected.append(contentsOf: preroll)   // the word's own beginning
                    preroll.removeAll()
                    collected.append(contentsOf: chunk)
                    let announce = !announcedSpeech
                    announcedSpeech = true
                    return Verdict(done: false, announceSpeech: announce)
                }
                preroll.append(contentsOf: chunk)
                if preroll.count > prerollLimit { preroll.removeFirst(preroll.count - prerollLimit) }
                return Verdict(done: elapsed >= openingWindow, announceSpeech: false)
            }
        }

        /// True exactly once — the guard that keeps the continuation from double-resuming.
        func markFinished() -> Bool {
            lock.withLock {
                if finished { return false }
                finished = true
                return true
            }
        }

        func takeResult() -> [Float] {
            lock.withLock { speechStarted ? collected : [] }
        }

        private var debugAccumulated = 0.0
        private var debugPeak: Float = 0

        func debugTick(rms: Float, seconds: Double, to url: URL) {
            let line: String? = lock.withLock {
                debugPeak = max(debugPeak, rms)
                debugAccumulated += seconds
                guard debugAccumulated >= 1.0 else { return nil }
                let entry = "\(Date()) peakRMS=\(debugPeak) floor=\(noiseFloor) speechStarted=\(speechStarted) elapsed=\(elapsed)\n"
                debugAccumulated = 0
                debugPeak = 0
                return entry
            }
            guard let line, let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    private func teardown() {
        let engine: AVAudioEngine? = lock.withLock {
            defer { self.engine = nil }
            return self.engine
        }
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    // MARK: - Transcription

    /// The warm path first: a persistent `whisper-server` keeps the model loaded, so an
    /// utterance pays only inference — not a model load from disk every single time. If the
    /// server cannot be had, the one-shot CLI still works; slower, never wrong.
    private func transcribe(_ samples: [Float]) async throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aliya-whisper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wav = dir.appendingPathComponent("utterance.wav")
        try Self.writeWAV(samples, to: wav)

        // While the debug flag is up, keep the last capture where a person can play it back —
        // "what did he actually hear" should never be a matter of opinion.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIRobot")
        if FileManager.default.fileExists(atPath: support.appendingPathComponent("voice-debug").path) {
            let keep = support.appendingPathComponent("last-capture.wav")
            try? FileManager.default.removeItem(at: keep)
            try? FileManager.default.copyItem(at: wav, to: keep)
        }

        if let text = try? await transcribeViaServer(wav: wav) {
            return text
        }
        return try transcribeViaCLI(wav: wav, outBase: dir.appendingPathComponent("out"))
    }

    private func transcribeViaCLI(wav: URL, outBase: URL) throws -> String {
        let process = Process()
        process.executableURL = binary
        process.arguments = [
            "-m", model.path, "-f", wav.path, "-l", language,
            "-t", "\(max(4, ProcessInfo.processInfo.activeProcessorCount - 2))",
            "--prompt", "അളിയാ, Aliya, യൂട്യൂബ്, YouTube, play",
            "--no-timestamps", "--output-txt", "--output-file", outBase.path,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SpeechRecognizerError.failed(detail: "whisper exited \(process.terminationStatus)")
        }
        let text = (try? String(contentsOf: outBase.appendingPathExtension("txt"), encoding: .utf8)) ?? ""
        return text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - The warm server

    private static let serverPort = 8642
    private var serverProcess: Process?

    deinit {
        // The server is this recogniser's child; a language switch that replaces the recogniser
        // must not leave a ~700MB model idling in memory.
        serverProcess?.terminate()
    }

    private func transcribeViaServer(wav: URL) async throws -> String {
        try await ensureServer()

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(Self.serverPort)/inference")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        let boundary = "aliya-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("language", language)
        field("temperature", "0.0")
        // Bias the decoder toward the words that matter here. On a short utterance like a name,
        // this is the difference between "അളിയാ" and a hallucinated word in the wrong script —
        // and on pure noise it makes Whisper output nothing instead of inventing something.
        field("prompt", "അളിയാ, Aliya, യൂട്യൂബ്, YouTube, play")
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"utterance.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(try Data(contentsOf: wav))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String else {
            throw SpeechRecognizerError.failed(detail: "whisper server gave no transcript")
        }
        return text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Start the server if it is not already answering, and wait until it is warm.
    private func ensureServer() async throws {
        if await serverAnswers() { return }

        let existing: Process? = lock.withLock { serverProcess }
        if existing == nil || existing?.isRunning != true {
            // A stale server from a crashed run holds the port and a mountain of memory.
            let cleanup = Process()
            cleanup.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            cleanup.arguments = ["-f", "whisper-server.*--port \(Self.serverPort)"]
            try? cleanup.run()
            cleanup.waitUntilExit()

            let serverBinary = binary.deletingLastPathComponent().appendingPathComponent("whisper-server")
            guard FileManager.default.isExecutableFile(atPath: serverBinary.path) else {
                throw SpeechRecognizerError.unavailable(detail: "whisper-server not installed")
            }
            let process = Process()
            process.executableURL = serverBinary
            process.arguments = [
                "-m", model.path, "--host", "127.0.0.1", "--port", "\(Self.serverPort)",
                "-l", language,
                "-t", "\(max(4, ProcessInfo.processInfo.activeProcessorCount - 2))",
            ]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            lock.withLock { serverProcess = process }
        }

        // Loading the model takes a few seconds once; poll until it answers.
        for _ in 0..<60 {
            if await serverAnswers() { return }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw SpeechRecognizerError.unavailable(detail: "whisper server did not come up")
    }

    private func serverAnswers() async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(Self.serverPort)/health")!)
        request.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// 16-bit PCM, 16kHz, mono — the classic WAV whisper.cpp reads.
    private static func writeWAV(_ samples: [Float], to url: URL) throws {
        var pcm = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1, min(1, sample))
            var value = Int16(clamped * 32767)
            withUnsafeBytes(of: &value) { pcm.append(contentsOf: $0) }
        }
        var header = Data()
        func put(_ text: String) { header.append(contentsOf: text.utf8) }
        func put32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { header.append(contentsOf: $0) } }
        func put16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { header.append(contentsOf: $0) } }
        put("RIFF"); put32(UInt32(36 + pcm.count)); put("WAVE")
        put("fmt "); put32(16); put16(1); put16(1); put32(16000); put32(32000); put16(2); put16(16)
        put("data"); put32(UInt32(pcm.count))
        try (header + pcm).write(to: url)
    }
}
#endif
