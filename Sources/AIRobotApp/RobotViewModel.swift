import AppKit
import Foundation
import Observation
import RobotEngine
import RobotIPC
import RobotKit
import RobotReasoning
import RobotSkills
import RobotVoice
import SwiftUI
import UniformTypeIdentifiers

/// Bridges the robot actor to SwiftUI.
///
/// The engine is deliberately UI-free — it has to run headless in the CLI — so something has to
/// own the main-actor mirror of its state. That is this: it holds `@Observable` snapshots, and
/// every mutation of them happens on the main actor while every read of the robot happens on
/// the robot's own actor.
@MainActor
@Observable
final class RobotViewModel {

    // MARK: Observed state

    private(set) var robot: Robot?
    private(set) var bootstrapError: String?
    private(set) var isBusy = false

    private(set) var state = ComputerState()
    private(set) var events: [StateEvent] = []
    private(set) var logs: [LogEvent] = []
    private(set) var permissions: [PermissionStatus] = []
    private(set) var executors: [ExecutorSummary] = []
    private(set) var adapters: [AdapterSummary] = []
    private(set) var controlMode: RobotControl.Mode = .running

    var selectedApplication: ApplicationID?
    var selectedWindow: WindowID?
    var elementFilter = ""
    var onlyInteractive = true

    /// A pending approval, surfaced as a sheet.
    ///
    /// The whole safety design comes down to a human seeing this before anything risky happens,
    /// so it lives at the top of the view model rather than buried in a service.
    private(set) var pendingApproval: PendingApproval?

    private(set) var taskGoalStorage = ""
    var taskGoal: String {
        get { taskGoalStorage }
        set { taskGoalStorage = newValue }
    }
    private(set) var taskOutput: String = ""
    private(set) var isRunningTask = false {
        didSet {
            guard isRunningTask != oldValue else { return }
            // The yellow frame: visible exactly while he acts, gone the moment he stops.
            if isRunningTask { ActivityBorderShared.instance.show() }
            else { ActivityBorderShared.instance.hide() }
        }
    }
    /// The step-by-step record of the last task: what was expected, what was observed, and
    /// whether it verified. This is the answer to "did it actually work", and it is the reason
    /// the window shows more than a success tick.
    private(set) var taskSteps: [StepRecord] = []

    private(set) var skills: [Skill] = []
    private(set) var skillFailures: [String: [SkillFailure]] = [:]
    private(set) var reasoning = ReasoningStatus()
    private(set) var runningSkillID: String?

    // MARK: Voice input (push-to-talk)

    /// Live microphone → text. Off to the side of the reasoning: this produces a command string,
    /// and the user chooses what happens to it. See `RobotVoice`.
    private let voice = VoiceCommandController(
        recognizer: RobotViewModel.makeRecognizer(), requiresReview: true
    )
    private(set) var isListening = false
    private(set) var partialTranscript = ""
    private(set) var voiceError: String?
    /// The transcript waiting for the user to confirm or edit before it becomes the command.
    private(set) var pendingTranscript: String?

    private static func makeRecognizer() -> any SpeechRecognizer {
        #if canImport(Speech)
        return AppleSpeechRecognizer()
        #else
        return ScriptedSpeechRecognizer([])
        #endif
    }

    // MARK: Aliya

    /// The language he can actually *say* out loud. Malayalam text through an English voice is
    /// not an accent — it is silence, which reads as "he ignored me". So until a Malayalam voice
    /// is installed, his spoken replies stay English while his ears stay Malayalam, and the
    /// language note says exactly that.
    private var speakableLanguage: AssistantLanguage {
        #if canImport(Speech)
        if aliyaLanguage == .malayalam,
           !AppleSpeechSynthesizer.voiceAvailable(language: "ml-IN"),
           PiperSpeechSynthesizer.standard(languagePrefix: "ml") == nil {
            return .indianEnglish
        }
        #endif
        return aliyaLanguage
    }

    /// The spoken persona. He hears his name, narrates what he does, and says how it went.
    /// Built on first use — `@Observable` cannot track a `lazy var`, and the assistant needs
    /// `self` for its callbacks.
    @ObservationIgnored private var aliyaStorage: AliyaAssistant?
    var aliya: AliyaAssistant {
        if let existing = aliyaStorage { return existing }
        let assistant = AliyaAssistant(
            robot: { [weak self] in self?.robot },
            voice: RobotViewModel.makeVoice(language: speakableLanguage),
            language: speakableLanguage,
            speakEnabled: { [weak self] in self?.speakResponses ?? false }
        )
        aliyaStorage = assistant
        return assistant
    }

    /// Which language he replies in. Recognition stays on-device; where the OS lacks a half of
    /// a language — no Malayalam recogniser, no Malayalam voice installed — the note says so
    /// rather than the app pretending.
    var aliyaLanguage: AssistantLanguage = AssistantLanguage(
        rawValue: UserDefaults.standard.string(forKey: "aliya.language") ?? ""
    ) ?? .indianEnglish {
        didSet {
            UserDefaults.standard.set(aliyaLanguage.rawValue, forKey: "aliya.language")
            aliya.setLanguage(speakableLanguage, voice: Self.makeVoice(language: speakableLanguage))
            if wakeEnabled {
                aliya.stopListening()
                startAliya()
            }
        }
    }

    /// What this machine can and cannot do in the chosen language.
    var aliyaLanguageNote: String? {
        #if canImport(Speech)
        guard aliyaLanguage == .malayalam else { return nil }
        var missing: [String] = []
        let whisperReady = WhisperSpeechRecognizer.standard(language: "ml") != nil
        if !AppleSpeechRecognizer.supportsOnDevice(locale: "ml-IN") && !whisperReady {
            missing.append("macOS has no on-device Malayalam speech recognition — he listens in "
                + "English (India) and still hears his name in Malayalam")
        }
        if !AppleSpeechSynthesizer.voiceAvailable(language: "ml-IN"),
           PiperSpeechSynthesizer.standard(languagePrefix: "ml") == nil {
            missing.append("no Malayalam voice is available (Apple ships none; the local Meera "
                + "voice is not installed) — he understands Malayalam but replies in English")
        }
        return missing.isEmpty ? nil : missing.joined(separator: "; ")
        #else
        return nil
        #endif
    }
    /// "Listening for Aliya" — the always-on wake word. Off by default: a microphone that is
    /// always open is the user's choice to make, and it persists once made.
    var wakeEnabled = UserDefaults.standard.bool(forKey: "aliya.wake") {
        didSet {
            UserDefaults.standard.set(wakeEnabled, forKey: "aliya.wake")
            if wakeEnabled {
                startAliya()
            } else {
                aliya.stopListening()
                aliyaState = "Not listening"
            }
        }
    }
    var speakResponses = UserDefaults.standard.object(forKey: "aliya.speak") as? Bool ?? true {
        didSet { UserDefaults.standard.set(speakResponses, forKey: "aliya.speak") }
    }
    private(set) var aliyaState = "Not listening"
    private(set) var aliyaSaid = ""
    /// What he is hearing right now, word by word — the live caption under the input.
    private(set) var aliyaHearing = ""
    /// The last full utterance he heard, shown even when it did not address him — proof of
    /// hearing beats silence. Cleared when a real command takes over the exchange.
    private(set) var aliyaHeard = ""
    /// Whether the last heard utterance contained his name.
    private(set) var aliyaHeardWake = false

    private static func makeVoice(language: AssistantLanguage = .indianEnglish) -> any SpeechSynthesizer {
        #if canImport(AVFoundation)
        // Malayalam: Apple's catalog has no ml-IN voice at all, so the Piper "Meera" model —
        // local, neural, real Malayalam — is the voice, when its install is present.
        if language == .malayalam, !AppleSpeechSynthesizer.voiceAvailable(language: "ml-IN"),
           let piper = PiperSpeechSynthesizer.standard(languagePrefix: "ml") {
            return piper
        }
        return AppleSpeechSynthesizer(language: language.rawValue)
        #else
        return ScriptedSpeechSynthesizer()
        #endif
    }

    private static func makeAliyaRecognizer(language: AssistantLanguage) -> any SpeechRecognizer {
        #if canImport(Speech)
        // Malayalam: the OS has no recogniser for it at all, so listening goes through Whisper
        // — a local multilingual model the robot runs itself (audio never leaves the Mac). Only
        // if that install is missing does he fall back to en-IN listening, which still hears
        // his name in either script.
        if language == .malayalam {
            if AppleSpeechRecognizer.supportsOnDevice(locale: "ml-IN") {
                return AppleSpeechRecognizer(locale: Locale(identifier: "ml-IN"))
            }
            if let whisper = WhisperSpeechRecognizer.standard(language: "ml") {
                return whisper
            }
        }
        return AppleSpeechRecognizer(locale: Locale(identifier: "en-IN"))
        #else
        return ScriptedSpeechRecognizer([])
        #endif
    }

    /// Whether a reasoning client — Claude, over MCP — is connected to the body right now.
    private(set) var brainConnected = false

    /// The MCP server runs for exactly as long as a client holds its stdio pipe open, so "is the
    /// process alive" is the connection state, checked rather than remembered.
    private func pollBrainLink() {
        Task.detached { [weak self] in
            while let self {
                let probe = Process()
                probe.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
                probe.arguments = ["-x", "airobot-mcp"]
                probe.standardOutput = Pipe()
                probe.standardError = Pipe()
                let connected: Bool
                do {
                    try probe.run()
                    probe.waitUntilExit()
                    connected = probe.terminationStatus == 0
                } catch {
                    connected = false
                }
                await MainActor.run { self.brainConnected = connected }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func startAliya() {
        pollBrainLink()
        aliya.onState = { [weak self] state in self?.aliyaState = state }
        aliya.onUtterance = { [weak self] text in
            self?.aliyaSaid = text
            ConversationLog.append(role: "aliya", kind: "said", text: text)
        }
        aliya.onHearing = { [weak self] text in self?.aliyaHearing = text }
        aliya.onHeard = { [weak self] text in
            guard let self else { return }
            // His own voice leaking past echo cancellation is not something anyone said.
            guard !self.aliya.isEcho(text) else { return }
            self.aliyaHeard = text
            self.aliyaHeardWake = WakeWord().detect(in: text) != nil
            // The record that makes "I said hello and nothing happened" answerable: what the
            // microphone actually heard, and whether his name was in it.
            ConversationLog.append(role: "user", kind: "heard", text: text,
                                   meta: ["wake": self.aliyaHeardWake ? "yes" : "no"])
        }
        aliya.onCommand = { [weak self] command in
            guard let self else { return }
            guard !self.aliya.isEcho(command) else { return }
            self.aliyaHearing = ""
            self.aliyaHeard = ""
            self.taskGoal = command
            Task { await self.runAliyaCommand(command) }
        }
        aliya.startListening(recognizer: Self.makeAliyaRecognizer(language: aliyaLanguage))
    }

    /// Run a command the way Aliya does: recognised media flows first, everything else as an
    /// ordinary robot goal — with the outcome spoken either way.
    // MARK: - Photo attachment

    /// A picture the next command should read. One-shot: consumed when the command runs.
    private(set) var attachedImage: NSImage?
    private(set) var attachedImageURL: URL?

    /// Pick an image to hand Aliya. She reads it on-device — see `ImageTextReader`.
    func attachImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .heic, .gif, .bmp, .image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        panel.message = "Pick a photo for Aliya to read"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attachedImageURL = url
        attachedImage = NSImage(contentsOf: url)
        ConversationLog.append(role: "user", kind: "image", text: url.lastPathComponent,
                               meta: ["path": url.path])
    }

    func clearAttachment() {
        attachedImage = nil
        attachedImageURL = nil
    }

    /// Read the attached photo and act on its text. Local OCR, then: the text always lands on the
    /// clipboard so it is usable anywhere at once — that is Aliya's edge, a picture turned into
    /// something you can paste — and the verb in the command steers a further action (type it,
    /// search it, open a link it contains). "Read text & act", exactly.
    private func handleImageCommand(_ command: String, imageURL: URL) async {
        isRunningTask = true
        defer { isRunningTask = false }
        clearAttachment()
        let malayalam = aliyaLanguage == .malayalam
        taskGoal = command.isEmpty ? "Read the photo" : command
        aliyaSaid = ""
        await aliya.say(malayalam ? "ചിത്രം വായിക്കുന്നു…" : "Reading the photo…")

        let result = await ImageTextReader.read(imageURL)
        guard !result.text.isEmpty else {
            taskOutput = "No readable text found in the image."
            await aliya.reportFailure(malayalam
                ? "ചിത്രത്തിൽ വായിക്കാവുന്ന എഴുത്ത് കണ്ടില്ല." : "I couldn't find readable text in that photo.")
            return
        }
        let text = result.text

        // Always: onto the clipboard, ready to paste anywhere.
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        let lowered = command.lowercased()
        if ["type", "paste", "write", "enter", "fill"].contains(where: lowered.contains) {
            _ = await robot?.perform(.typeText(text))
            taskOutput = "Typed (also copied):\n\(text)"
            await aliya.reportDone(malayalam ? "എഴുതി, പകർത്തുകയും ചെയ്തു." : "typed it — and copied it")
        } else if ["search", "google", "look up"].contains(where: lowered.contains) {
            let query = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
            _ = await robot?.perform(.openURL("https://www.google.com/search?q=\(query)", application: nil))
            taskOutput = "Searching:\n\(text)"
            await aliya.reportDone(malayalam ? "തിരയുന്നു." : "searching for it")
        } else if lowered.contains("open"), let link = Self.firstLink(in: text) {
            _ = await robot?.perform(.openURL(link, application: nil))
            taskOutput = "Opening \(link)\n\n(text also copied)"
            await aliya.reportDone(malayalam ? "തുറക്കുന്നു." : "opening the link")
        } else {
            taskOutput = text
            aliyaSaid = text
            let count = result.lineCount
            await aliya.say(malayalam
                ? "ഇതാണ് എഴുതിയിരിക്കുന്നത്. പകർത്തി. ഒട്ടിക്കാൻ തയ്യാർ."
                : "Here's what it says — copied to your clipboard, \(count) line\(count == 1 ? "" : "s"). Paste it anywhere.")
        }
        await refreshLightweight()
    }

    /// The first web/email/phone link Vision found in the text, for "open this".
    static func firstLink(in text: String) -> String? {
        let types = NSTextCheckingResult.CheckingType.link.rawValue
        guard let detector = try? NSDataDetector(types: types) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        return detector.firstMatch(in: text, range: range)?.url?.absoluteString
    }

    /// Run the robot's own Figma export, driven from a sentence.
    ///
    /// The work lives in the bundled `airobot` helper — the same binary that pulled 651 images
    /// into 93 titled folders — so this does not reimplement it; it runs it and narrates the
    /// progress it prints. Streaming the helper's output is what keeps a five-minute job from
    /// looking like a hang.
    private func runFigmaPull(_ request: FigmaRequest) async {
        isRunningTask = true
        defer { isRunningTask = false }
        let malayalam = aliyaLanguage == .malayalam
        taskGoal = "Download \(request.title) images from Figma"
        ConversationLog.append(role: "robot", kind: "figma.start", text: request.title,
                               meta: ["file": request.fileKey, "node": request.nodeID,
                                      "out": request.outputDirectory.path])

        await aliya.say(malayalam
            ? "ഫിഗ്മയിൽ നിന്ന് ചിത്രങ്ങൾ എടുക്കുന്നു. കുറച്ച് സമയം എടുക്കും."
            : "Downloading the \(request.title) images from Figma — this takes a few minutes.")

        let helper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/airobot")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            taskOutput = "The bundled airobot helper is missing."
            await aliya.reportFailure("my helper is missing")
            return
        }

        let process = Process()
        process.executableURL = helper
        process.arguments = [
            "figma", "pull", request.fileKey, request.nodeID,
            "--out", request.outputDirectory.path,
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
        } catch {
            taskOutput = "Could not start the export: \(error.localizedDescription)"
            await aliya.reportFailure("I couldn't start the export")
            return
        }

        var lastSpokenBucket = 0
        var tail: [String] = []
        do {
            for try await line in pipe.fileHandleForReading.bytes.lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                tail.append(trimmed)
                if tail.count > 12 { tail.removeFirst() }
                taskOutput = tail.joined(separator: "\n")

                // Speak every 150 images, so it is clearly alive without narrating every file.
                if let match = trimmed.range(of: #"downloaded (\d+)/"#, options: .regularExpression),
                   let count = Int(trimmed[match].filter(\.isNumber)) {
                    let bucket = count / 150
                    if bucket > lastSpokenBucket {
                        lastSpokenBucket = bucket
                        await aliya.say(malayalam ? "\(count) ചിത്രങ്ങൾ കഴിഞ്ഞു."
                                                  : "\(count) images so far.")
                    }
                }
            }
        } catch {
            // A broken pipe just means the helper finished; the exit status below is the truth.
        }
        process.waitUntilExit()

        let folders = (try? FileManager.default.contentsOfDirectory(
            at: request.outputDirectory, includingPropertiesForKeys: nil
        ).filter(\.hasDirectoryPath).count) ?? 0
        let files = (FileManager.default.enumerator(
            at: request.outputDirectory, includingPropertiesForKeys: [.isRegularFileKey]
        )?.allObjects as? [URL])?.filter { !$0.hasDirectoryPath }.count ?? 0

        ConversationLog.append(role: "robot", kind: "figma.done", text: "\(files) files",
                               meta: ["folders": "\(folders)", "exit": "\(process.terminationStatus)"])

        if process.terminationStatus == 0, folders > 0 {
            taskOutput = "Saved \(files) images into \(folders) folders at "
                + request.outputDirectory.path
            await aliya.reportDone(malayalam
                ? "\(folders) ഫോൾഡറുകളിൽ ചിത്രങ്ങൾ സേവ് ചെയ്തു."
                : "saved them into \(folders) folders in your Downloads")
        } else {
            await aliya.reportFailure(malayalam ? "ഡൗൺലോഡ് പൂർത്തിയായില്ല."
                                                : "the export didn't finish")
        }
        await refreshLightweight()
    }

    /// Send a request to the Claude Code brain and narrate the answer. The body's deterministic
    /// flows are tried first; this is the fallback that makes the box answer anything.
    private func runWithBrain(_ command: String) async {
        isRunningTask = true
        defer { isRunningTask = false }
        taskGoal = command
        let mcp = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/airobot-mcp").path
        guard let brain = ClaudeBrain.locate(mcpServerPath: mcp) else {
            taskOutput = "No brain available. Install Claude Code, or ask in Claude Desktop "
                + "(the airobot server is connected there)."
            await aliya.reportFailure("I don't have a brain connected for that")
            return
        }
        await aliya.say(aliyaLanguage == .malayalam ? "ആലോചിക്കുന്നു…" : "Thinking…")
        do {
            let reply = try await brain.ask(command)
            taskOutput = reply.text
            ConversationLog.append(role: "aliya", kind: "brain", text: reply.text,
                                   meta: reply.costUSD.map { ["cost": String(format: "%.4f", $0)] } ?? [:])
            await aliya.say(reply.text)
        } catch {
            taskOutput = "Brain error: \(error)"
            await aliya.reportFailure("my brain couldn't finish that")
        }
    }

    func runAliyaCommand(_ command: String) async {
        ConversationLog.append(role: "user", kind: "input", text: command)

        // A photo in hand changes everything: read it and act on its text, before anything else.
        if let imageURL = attachedImageURL {
            await handleImageCommand(command, imageURL: imageURL)
            return
        }

        // "Can you play X on YouTube", "please download …", "hey Aliya, …" — strip the polite
        // wrapper so the instant local flows still claim it rather than paying the brain to.
        var forFlows = command
        for prefix in ["can you ", "could you ", "would you ", "will you ", "please ",
                       "hey aliya, ", "hey aliya ", "aliya, ", "aliya "] {
            if forFlows.lowercased().hasPrefix(prefix) {
                forFlows = String(forFlows.dropFirst(prefix.count))
            }
        }

        // "Download all the images from this Figma frame" — the robot's own export, by sentence.
        if let figma = FigmaRequest.parse(forFlows) {
            await runFigmaPull(figma)
            return
        }

        // Small talk stays talk. "Hello" is a greeting, not a goal for the robot to attempt.
        let normalized = command.lowercased().trimmingCharacters(in: .punctuationCharacters)
        let greetings = ["hello", "hi", "hey", "hello there", "hi there", "ഹലോ", "ഹായ്",
                         "നമസ്കാരം", "hello aliya", "hi aliya"]
        if greetings.contains(normalized) {
            await aliya.say(aliyaLanguage == .malayalam
                ? "ഹലോ! ഞാൻ അളിയ. എന്തു ചെയ്യണം?"
                : "Hello! I'm Aliya. What should I do?")
            return
        }

        // Small talk he can answer himself — and the one question he is the world's expert on.
        if ["how are you", "how are you doing", "how r u", "സുഖമാണോ"]
            .contains(where: { normalized.hasPrefix($0) }) {
            await aliya.say(aliyaLanguage == .malayalam
                ? "സുഖം! പറയൂ, എന്തു ചെയ്യണം?"
                : "I'm doing great — ready to work. What should I do?")
            return
        }
        if normalized == "help"
            || ["what can you do", "your powers", "about you", "who are you", "what are you"]
                .contains(where: { normalized.contains($0) }) {
            taskOutput = """
            I'm Aliya — this Mac's robot body. Commands I handle right here:
              • "play <song> on YouTube" — searched and played in my own browser
              • "download all images from <Figma link>" — a folder per activity, steps inside
              • 📷 attach a photo — I read its text on-device, copy it, type it, or search it
              • I listen for my name ("Aliya, …"), speak replies, and understand Malayalam

            When BRAIN: Claude shows in the toolbar, Claude is connected over MCP: it can observe
            this Mac through me — including screenshots — and drive everything I can do. Open
            questions belong there; this box is for direct commands.
            """
            await aliya.say(aliyaLanguage == .malayalam
                ? "ഞാൻ അളിയ — ഈ മാക്കിന്റെ റോബോട്ട്. യൂട്യൂബ്, ഫിഗ്മ, ഫോട്ടോ വായന — നേരിട്ട് പറയൂ. ബാക്കി ക്ലോഡിനോട് ചോദിക്കൂ."
                : "I'm Aliya — this Mac's robot body. I play YouTube, pull Figma images, and read "
                    + "photos right here. And when Claude is connected, it can drive everything "
                    + "through me — ask it anything in Claude Desktop.")
            return
        }

        if let media = MediaCommand.parse(forFlows) {
            isRunningTask = true
            defer { isRunningTask = false }
            let played = await aliya.playOnYouTube(media)
            taskOutput = played ? "Playing \(media.query) on YouTube." : "Could not play \(media.query)."
            await refreshLightweight()
            return
        }

        // Everything else goes to the brain: Claude Code, headless, on the user's own
        // subscription, holding Aliya's tools. This is the "answer anything, do anything" tier —
        // reached only after the instant local flows above decline. It both converses and acts.
        // The brain owns its own reply and spoken response; nothing more to add here.
        await runWithBrain(command)
    }

    private var eventTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    struct PendingApproval: Identifiable {
        let id = UUID()
        let request: ApprovalRequest
        let respond: @Sendable (ApprovalDecision) -> Void
    }

    // MARK: Lifecycle

    /// Start the daemon as a child of this app, so it inherits the app's Accessibility grant.
    ///
    /// Launched by launchd instead, the daemon runs in a context with no Accessibility and every
    /// tool a reasoning client calls comes back empty — the accessibility tree is simply invisible
    /// to it. Spawned by the app, which *is* granted, the daemon reads the screen normally. This is
    /// what lets Claude (over MCP) actually see and drive the Mac, not just connect.
    static func ensureDaemonRunning() {
        // Always restart it, never reuse a survivor. A daemon spawned before a permission was
        // granted keeps running without that permission — and because a detached child outlives
        // the app that made it, "reuse if present" silently pins you to the stale one. Killing and
        // respawning on every launch is what makes a freshly-granted permission actually take:
        // the daemon the app talks to is always the one this launch started, under this app's
        // identity and with today's grants.
        let kill = Process()
        kill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        kill.arguments = ["-x", "airobotd"]
        kill.standardError = Pipe()
        try? kill.run(); kill.waitUntilExit()
        Thread.sleep(forTimeInterval: 0.8)

        let daemon = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/airobotd")
        guard FileManager.default.isExecutableFile(atPath: daemon.path) else { return }
        let process = Process()
        process.executableURL = daemon
        // "medium" so a connected brain can actually operate the Mac — click, type, drag, open —
        // through the MCP tools, which have no way to answer an approval prompt. HIGH-risk verbs
        // (quit, force-terminate, destructive shell) still require a real approver and are refused
        // over MCP, which is the intended stop for "submit", "delete", and their kind.
        process.arguments = ["--auto-approve", "medium"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    func start() async {
        guard robot == nil else { return }
        isBusy = true
        defer { isBusy = false }

        // Bring up the socket daemon under this app's identity, so Claude's tools reach a body
        // that can actually see the screen.
        Self.ensureDaemonRunning()

        var configuration = RobotConfiguration(
            logLevel: .debug,
            autoApproveUpTo: .low,
            approvalHandler: { [weak self] request in
                await self?.requestApproval(request) ?? .denied(reason: "the app is shutting down")
            }
        )
        // The keychain first, the environment only as a fallback — the same resolution the daemon
        // uses. Absent one, the robot runs local-only, which is a supported mode.
        configuration.reasoningProvider = ReasoningProviderFactory.anthropic()

        do {
            let robot = try await Robot.bootstrap(configuration)
            self.robot = robot
            await refreshAll()
            startEventStream(robot)
            startPeriodicRefresh()
            if wakeEnabled { startAliya() }
        } catch {
            bootstrapError = "\(error)"
        }
    }

    private func requestApproval(_ request: ApprovalRequest) async -> ApprovalDecision {
        await withCheckedContinuation { continuation in
            let responded = Locked(false)
            let pending = PendingApproval(request: request) { decision in
                guard responded.swap(true) == false else { return }
                continuation.resume(returning: decision)
            }
            self.pendingApproval = pending
        }
    }

    /// Answer the visible approval sheet, and dismiss it.
    func resolveApproval(_ decision: ApprovalDecision) {
        guard let pending = pendingApproval else { return }
        pendingApproval = nil
        pending.respond(decision)
    }

    private func startEventStream(_ robot: Robot) {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            for await batch in await robot.stateEventBatches() {
                guard let self else { return }
                await MainActor.run {
                    self.events.insert(contentsOf: batch, at: 0)
                    if self.events.count > 300 { self.events.removeLast(self.events.count - 300) }
                }
            }
        }
    }

    private func startPeriodicRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                await self?.refreshLightweight()
            }
        }
    }

    private func refreshLightweight() async {
        guard let robot else { return }
        logs = robot.recentLogs(limit: 400)
        permissions = await robot.permissionStatuses()
        controlMode = await robot.controlMode()
        state = await robot.getState()
    }

    func refreshAll() async {
        guard let robot else { return }
        isBusy = true
        defer { isBusy = false }

        _ = try? await robot.observe(.applicationsAndWindows)
        state = await robot.getState()
        events = await robot.recentEvents(limit: 200)
        logs = robot.recentLogs(limit: 400)
        permissions = await robot.permissionStatuses()
        executors = await robot.executorSummary()
        adapters = await robot.adapterSummary()
        controlMode = await robot.controlMode()
        reasoning = await robot.reasoningStatus()
        await refreshSkills()
    }

    /// Read the full element tree for one application. Expensive, so it is always explicit.
    func loadTree(for application: ApplicationID) async {
        guard let robot, let node = state.application(application) else { return }
        isBusy = true
        defer { isBusy = false }

        let selector: ApplicationSelector = node.bundleIdentifier.map { .bundleIdentifier($0) }
            ?? .processIdentifier(node.processIdentifier)
        _ = try? await robot.observe(.application(selector))
        state = await robot.getState()
    }

    // MARK: Skills

    func refreshSkills() async {
        guard let robot else { return }
        skills = ((try? await robot.skillStore.allSkills()) ?? [])
            .sorted { ($0.status.rawValue, $0.name) < ($1.status.rawValue, $1.name) }
        for skill in skills where skill.failureCount > 0 {
            skillFailures[skill.id] = (try? await robot.skillStore.failures(forSkill: skill.id)) ?? []
        }
    }

    /// Run one skill because a person asked for it by name.
    ///
    /// The only way an unproven candidate is ever executed, which is why it is a button rather
    /// than something that happens on its own.
    func runSkill(_ skill: Skill) async {
        guard let robot, runningSkillID == nil else { return }
        runningSkillID = skill.id
        defer { runningSkillID = nil }

        let result = try? await robot.runSkill(id: skill.id)
        taskOutput = result?.describedText ?? "the skill could not be run"
        taskSteps = result?.steps ?? []
        await refreshSkills()
        await refreshLightweight()
    }

    // MARK: Control

    func pause() async { await robot?.pause(); controlMode = await robot?.controlMode() ?? .running }
    func resume() async { await robot?.resume(); controlMode = await robot?.controlMode() ?? .running }

    func emergencyStop() async {
        await robot?.emergencyStop(reason: "stopped from the app")
        // Any parked approval must be released, or the stopped task waits forever on a sheet
        // nobody is looking at any more.
        resolveApproval(.denied(reason: "the robot was stopped"))
        controlMode = await robot?.controlMode() ?? .stopped
    }

    func resetControl() async { await robot?.resetControl(); controlMode = await robot?.controlMode() ?? .running }

    // MARK: Tasks

    func setGoal(_ goal: String) { taskGoal = goal }

    func runTask() async {
        guard let robot, !taskGoal.isEmpty, !isRunningTask else { return }
        isRunningTask = true
        taskOutput = "Running…"
        defer { isRunningTask = false }

        let result = await robot.run(goal: taskGoal)
        taskOutput = result.describedText
        taskSteps = result.steps
        await refreshLightweight()
        await refreshSkills()
    }

    // MARK: Voice control (push-to-talk)

    /// Press-and-listen. Produces a transcript the user reviews before it becomes the command —
    /// a misheard instruction is caught by eye, not acted on. The transcript never leaves the
    /// machine on its own: from here it is either run locally or, in the MCP setup, spoken to
    /// Claude Desktop by the user.
    func startVoice() async {
        voiceError = nil
        partialTranscript = ""
        pendingTranscript = nil
        await voice.onPartial { [weak self] partial in
            Task { @MainActor in self?.partialTranscript = partial.text }
        }
        isListening = true
        let result = await voice.startListening()
        isListening = false
        switch result {
        case .success(let transcript):
            pendingTranscript = transcript.text
            taskGoal = transcript.text
        case .failure(let error):
            // Silence is not an incident. The scary Apple error for "you said nothing" becomes
            // a one-line nudge; real failures keep their full description.
            if case SpeechRecognizerError.noSpeechDetected = error {
                voiceError = "I didn't catch anything — press the mic and speak."
            } else {
                voiceError = error.description
            }
        }
    }

    func stopVoice() async { await voice.stopListening() }

    func cancelVoice() async {
        await voice.cancel()
        isListening = false
        partialTranscript = ""
        pendingTranscript = nil
    }

    /// Accept the reviewed transcript (possibly edited) as the command to run.
    func confirmVoice(_ edited: String) async {
        _ = await voice.confirm(edited)
        pendingTranscript = nil
        taskGoal = edited
    }

    var voiceAvailable: Bool {
        #if canImport(Speech)
        return true
        #else
        return false
        #endif
    }

    // MARK: Derived views

    var visibleElements: [UIElementNode] {
        guard let windowID = selectedWindow else { return [] }
        var elements = state.elements(in: windowID)
        if onlyInteractive { elements = elements.filter(\.isInteractable) }
        if !elementFilter.isEmpty {
            let needle = elementFilter.lowercased()
            elements = elements.filter { $0.compactDescription.lowercased().contains(needle) }
        }
        return elements.sorted {
            ($0.frame?.minY ?? 0, $0.frame?.minX ?? 0) < ($1.frame?.minY ?? 0, $1.frame?.minX ?? 0)
        }
    }

    var sortedApplications: [ApplicationNode] {
        state.applications.values
            .filter(\.isRegularApplication)
            .sorted { ($0.isActive ? 0 : 1, $0.name) < ($1.isActive ? 0 : 1, $1.name) }
    }

    var hasAccessibility: Bool {
        permissions.first { $0.kind == .accessibility }?.isGranted ?? false
    }
}

/// A tiny lock, so the approval continuation is resumed exactly once.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func swap(_ new: Value) -> Value {
        lock.lock(); defer { lock.unlock() }
        let old = value; value = new; return old
    }
}
