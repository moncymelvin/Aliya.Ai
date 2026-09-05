import Foundation

/// A voice Apple does not have, spoken anyway — locally.
///
/// Apple's entire TTS catalog carries no Malayalam at all (checked against the framework's own
/// language map, not guessed). So for "pure Malayalam" replies Aliya brings his own voice: a
/// Piper/VITS neural model ("Meera", ml_IN) run through sherpa-onnx in the robot's Python venv,
/// written to a WAV and played with `afplay`. Entirely offline — text never leaves the machine.
public final class PiperSpeechSynthesizer: SpeechSynthesizer, @unchecked Sendable {

    private let python: URL
    private let script: URL
    private let modelDir: URL
    private let lock = NSLock()
    private var current: Process?

    public init(python: URL, script: URL, modelDir: URL) {
        self.python = python
        self.script = script
        self.modelDir = modelDir
    }

    /// The standard install: the robot's tts venv, its speak script, and a voice model directory
    /// for the language. Nil when any piece is missing — the caller falls back honestly.
    public static func standard(languagePrefix: String) -> PiperSpeechSynthesizer? {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIRobot")
        let python = support.appendingPathComponent("tts-venv/bin/python3")
        let script = support.appendingPathComponent("aliya-tts.py")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: script.path) else { return nil }

        let models = support.appendingPathComponent("models")
        let candidates = (try? FileManager.default.contentsOfDirectory(atPath: models.path)) ?? []
        // A voice directory names its language: vits-piper-ml_IN-meera-medium.
        guard let match = candidates.first(where: {
            $0.lowercased().contains("-\(languagePrefix.lowercased())_") && $0.hasPrefix("vits-")
        }) else { return nil }
        return PiperSpeechSynthesizer(
            python: python, script: script, modelDir: models.appendingPathComponent(match))
    }

    public func speak(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let wav = FileManager.default.temporaryDirectory
            .appendingPathComponent("aliya-say-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wav) }

        // Synthesize.
        let synth = Process()
        synth.executableURL = python
        synth.arguments = [script.path, modelDir.path, wav.path, trimmed]
        synth.standardOutput = FileHandle.nullDevice
        synth.standardError = FileHandle.nullDevice
        guard (try? run(synth)) != nil, synth.terminationStatus == 0,
              FileManager.default.fileExists(atPath: wav.path) else { return }

        // Play. Held under the lock so `stop()` can silence him mid-sentence.
        let play = Process()
        play.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        play.arguments = [wav.path]
        lock.withLock { current = play }
        _ = try? run(play)
        lock.withLock { current = nil }
    }

    public func stopSpeaking() async {
        lock.withLock { current?.terminate() }
    }

    public var isSpeaking: Bool {
        get async { lock.withLock { current != nil } }
    }

    /// Run a process to completion without blocking the cooperative pool on `waitUntilExit`.
    private func run(_ process: Process) throws {
        let semaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in semaphore.signal() }
        try process.run()
        semaphore.wait()
    }
}
