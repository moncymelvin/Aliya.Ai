import RobotEngine
import RobotKit
import RobotSkills
import RobotVoice
import SwiftUI

/// The live state-change stream. Direct evidence that perception is event-driven: switch
/// applications or open a window and rows appear, with nothing polling the screen.
struct EventFeed: View {
    @Environment(RobotViewModel.self) private var model
    @State private var significantOnly = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Toggle("Significant only", isOn: $significantOnly).toggleStyle(.checkbox)
                Spacer()
                Text("\(model.events.count) events")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(10)

            List(filtered.reversed(), id: \.self) { event in
                HStack(alignment: .top, spacing: 8) {
                    Text(RobotTimestamp.string(from: event.timestamp).suffix(12))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Text(event.source.name)
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 4)
                        .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                    Text(event.change.describedText)
                        .font(.callout)
                        .fontWeight(event.change.isSignificant ? .semibold : .regular)
                    Spacer()
                }
            }
        }
    }

    private var filtered: [StateEvent] {
        significantOnly ? model.events.filter(\.change.isSignificant) : model.events
    }
}

/// Aliya's home — the window's front door.
///
/// One centred column: who he is and whether he is listening, the one place to type or speak a
/// command, his toggles, and then what happened — his words, the verified steps, the raw output.
/// Everything a first-time user needs is on this screen; the debug surfaces answer "why" behind
/// the picker.
struct TaskRunner: View {
    @Environment(RobotViewModel.self) private var model
    @State private var goal = ""

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 14) {

            // Who he is, and whether he is listening.
            VStack(spacing: 4) {
                Image(systemName: model.wakeEnabled ? "waveform.circle.fill" : "waveform.circle")
                    .font(.system(size: 44))
                    .foregroundStyle(model.wakeEnabled ? .teal : .secondary)
                    .symbolEffect(.pulse, isActive: model.wakeEnabled && model.aliyaHearing.isEmpty)
                    // While words are actually arriving, the waveform ripples instead of pulsing.
                    .symbolEffect(.variableColor.iterative, isActive: !model.aliyaHearing.isEmpty)
                    .scaleEffect(model.aliyaHearing.isEmpty ? 1 : 1.12)
                    .animation(.spring(duration: 0.3), value: model.aliyaHearing.isEmpty)
                Text("Aliya")
                    .font(.title2.weight(.semibold))
                Text(model.wakeEnabled ? model.aliyaState : "Turn on listening, then say “Aliya, …”")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 10)

            // An attached photo, ready for the next command — with a thumbnail so you can see
            // what Aliya is about to read, and an ✕ to drop it.
            if let image = model.attachedImage {
                HStack(spacing: 8) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    Text("Photo attached — ask me to read, type, or search it")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        model.clearAttachment()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(6)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .transition(.opacity)
            }

            // The one place to ask.
            HStack(spacing: 8) {
                TextField("Ask Aliya — e.g. play Gangnam Style on YouTube", text: $goal)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .onSubmit(run)
                Button {
                    model.attachImage()
                } label: {
                    Image(systemName: "photo.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .help("Attach a photo for Aliya to read")
                if model.voiceAvailable {
                    MicrophoneButton()
                }
                Button {
                    run()
                } label: {
                    Label("Run", systemImage: "arrow.right.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled((goal.isEmpty && model.attachedImage == nil) || model.isRunningTask)
            }

            // What he is hearing, as he hears it — the live caption. Words stream in while you
            // speak; the line disappears when the utterance is final and becomes the command.
            if !model.aliyaHearing.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .symbolEffect(.variableColor.iterative)
                        .foregroundStyle(.teal)
                    Text(model.aliyaHearing == "…" ? "hearing you…" : model.aliyaHearing)
                        .font(.callout.italic())
                        .foregroundStyle(.teal)
                        .contentTransition(.interpolate)
                        .animation(.easeOut(duration: 0.15), value: model.aliyaHearing)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // The last thing he heard — shown even when it did not address him. "I said hello
            // and nothing happened" must never be ambiguous: either the words appear here (he
            // heard, but was not called by name), or they do not (the microphone missed it).
            if model.aliyaHearing.isEmpty, !model.aliyaHeard.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "ear")
                        .foregroundStyle(.secondary)
                    Text("heard: “\(model.aliyaHeard)”")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if !model.aliyaHeardWake {
                        Text("— say “Aliya” first to give a command")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .transition(.opacity)
            }

            VoiceStatus(goal: $goal)

            // His switches: the always-on ear, the voice, the language.
            HStack(spacing: 18) {
                Toggle("Listen for “Aliya”", isOn: $model.wakeEnabled)
                    .toggleStyle(.switch)
                Toggle("Speak replies", isOn: $model.speakResponses)
                    .toggleStyle(.switch)
                Picker("Language", selection: $model.aliyaLanguage) {
                    ForEach(AssistantLanguage.allCases, id: \.self) { language in
                        Text(language.displayName).tag(language)
                    }
                }
                .frame(maxWidth: 230)
            }
            .controlSize(.small)

            if let note = model.aliyaLanguageNote {
                Label(note, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            // The exchange: what was asked, what he said, whether he is working.
            if !model.taskGoal.isEmpty || !model.aliyaSaid.isEmpty || model.isRunningTask {
                VStack(alignment: .leading, spacing: 6) {
                    if !model.taskGoal.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Text("You").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Text(model.taskGoal).font(.callout)
                        }
                    }
                    if !model.aliyaSaid.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Text("Aliya").font(.caption.weight(.semibold)).foregroundStyle(.teal)
                            Text(model.aliyaSaid).font(.callout.italic())
                        }
                    }
                    if model.isRunningTask {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Working…").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.teal.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                // Selectable, like the output below it. A transcript you cannot copy out of is
                // half a transcript — and a wrong transcription is the first thing anyone wants
                // to paste back when reporting that he misheard them.
                .textSelection(.enabled)
            }

            if !model.taskSteps.isEmpty {
                StepRecordList(steps: model.taskSteps)
            }

            if !model.taskOutput.isEmpty {
                ScrollView {
                    Text(model.taskOutput)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 16)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
    }

    private func run() {
        guard !goal.isEmpty || model.attachedImage != nil else { return }
        let command = goal
        model.setGoal(command)
        goal = ""
        // Through Aliya, so typed and spoken commands behave identically: his flows first
        // ("play X on YouTube"), a photo's text next, the ordinary robot goal path otherwise —
        // narrated either way when speech is on.
        Task { await model.runAliyaCommand(command) }
    }
}


/// Hold-to-speak. The transcript is local and reviewable; nothing is sent while listening.
struct MicrophoneButton: View {
    @Environment(RobotViewModel.self) private var model

    var body: some View {
        Button {
            Task {
                if model.isListening {
                    await model.stopVoice()
                } else {
                    await model.startVoice()
                }
            }
        } label: {
            Image(systemName: model.isListening ? "mic.fill" : "mic")
                .foregroundStyle(model.isListening ? .red : .primary)
                .frame(width: 24)
        }
        .buttonStyle(.bordered)
        .help(model.isListening ? "Stop listening" : "Hold to speak")
        .keyboardShortcut(.space, modifiers: [.command])
    }
}

/// The live-transcript / review row. Shows what is being heard, lets the user edit it, and only
/// then does it become the command. A misheard instruction is caught here, by eye.
struct VoiceStatus: View {
    @Environment(RobotViewModel.self) private var model
    @Binding var goal: String

    var body: some View {
        Group {
            if model.isListening {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.partialTranscript.isEmpty ? "Listening…" : model.partialTranscript)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Cancel") { Task { await model.cancelVoice() } }
                        .controlSize(.small)
                }
                .padding(8)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            } else if let transcript = model.pendingTranscript {
                HStack(spacing: 8) {
                    Image(systemName: "text.quote").foregroundStyle(.secondary)
                    Text("Heard: \"\(transcript)\" — edit above if needed, then Run.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(8)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                .task { goal = transcript }
            } else if let error = model.voiceError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}

/// What each step was meant to achieve, and whether the world agreed afterwards.
///
/// The distinction this view exists to draw is between *done* and *verified*. An executor
/// reporting success has performed an action; whether the dialog closed is a different question,
/// and a step with nothing checkable about it says so rather than showing a green tick.
struct StepRecordList: View {
    let steps: [StepRecord]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(steps, id: \.index) { step in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: symbol(for: step))
                        .foregroundStyle(colour(for: step))
                        .help(help(for: step))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.intent).font(.caption)
                        if step.verification != .notChecked {
                            Text(step.verification == .verified
                                 ? "verified: \(step.expected)"
                                 : "expected \(step.expected), observed \(step.observed)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("nothing to verify — reported as unverified, not as verified")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if step.attempts.count > 1 {
                            Text("\(step.attempts.count) attempts"
                                 + (step.attempts.compactMap(\.recovery?.describedText).first.map { " · \($0)" } ?? ""))
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
    }

    private func symbol(for step: StepRecord) -> String {
        guard step.succeeded else { return "xmark.circle.fill" }
        switch step.verification {
        case .verified: return "checkmark.seal.fill"
        case .notChecked: return "checkmark.circle"
        case .failed: return "exclamationmark.triangle.fill"
        case .unverifiable: return "questionmark.circle"
        }
    }

    private func colour(for step: StepRecord) -> Color {
        guard step.succeeded else { return .red }
        switch step.verification {
        case .verified: return .green
        case .notChecked: return .secondary
        case .failed: return .orange
        case .unverifiable: return .orange
        }
    }

    private func help(for step: StepRecord) -> String {
        step.failure.map { "failed: \($0.rawValue)" } ?? step.verification.rawValue
    }
}

/// The skills this robot has, and what it took for each to be trusted.
struct SkillsView: View {
    @Environment(RobotViewModel.self) private var model

    var body: some View {
        List {
            if model.skills.isEmpty {
                ContentUnavailableView(
                    "Nothing learned yet",
                    systemImage: "brain",
                    description: Text("A skill is a saved workflow. It is never trusted until it "
                                      + "has worked here, twice, because somebody asked it to.")
                )
            }
            ForEach(model.skills, id: \.id) { skill in
                Section {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(skill.name).font(.headline)
                            Text(skill.describedText)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if !skill.triggerPhrases.isEmpty {
                                Text(skill.triggerPhrases.joined(separator: " · "))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            ForEach(model.skillFailures[skill.id] ?? [], id: \.self) { failure in
                                Text("✗ " + failure.describedText)
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) {
                            StatusBadge(status: skill.status)
                            // A candidate is never selected automatically, so this button is the
                            // only way one is ever tried. Two clean runs promote it.
                            Button(model.runningSkillID == skill.id ? "Running…" : "Run") {
                                Task { await model.runSkill(skill) }
                            }
                            .disabled(model.runningSkillID != nil)
                        }
                    }
                }
            }
        }
    }
}

struct StatusBadge: View {
    let status: Skill.Status

    var body: some View {
        Text(status.rawValue)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(colour.opacity(0.15), in: Capsule())
            .foregroundStyle(colour)
    }

    private var colour: Color {
        switch status {
        case .active: return .green
        case .candidate: return .blue
        case .superseded: return .secondary
        case .deprecated: return .orange
        }
    }
}

/// What the robot can do and how it will choose. Reading this top to bottom is the fastest way
/// to understand why a particular intent resolved the way it did.
struct CapabilitiesView: View {
    @Environment(RobotViewModel.self) private var model

    var body: some View {
        List {
            Section("Permissions") {
                ForEach(model.permissions, id: \.kind) { status in
                    HStack {
                        Image(systemName: status.isGranted ? "checkmark.circle.fill" : "xmark.circle")
                            .foregroundStyle(status.isGranted ? .green : .orange)
                        VStack(alignment: .leading) {
                            Text(status.kind.rawValue)
                            Text(status.detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Reasoning") {
                HStack(alignment: .top) {
                    Image(systemName: model.reasoning.available ? "brain.head.profile" : "brain")
                        .foregroundStyle(model.reasoning.available ? .green : .secondary)
                    VStack(alignment: .leading) {
                        Text(model.reasoning.describedText)
                        Text(model.reasoning.available
                             ? "Consulted only when a skill, a parse and the screen have all failed."
                             : "The robot runs local-only: goals it cannot resolve are reported, not guessed.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Executors, in the order they are tried") {
                ForEach(model.executors) { executor in
                    HStack {
                        Text("\(executor.tier.rawValue)")
                            .font(.caption.monospacedDigit())
                            .frame(width: 18)
                            .foregroundStyle(.secondary)
                        Text(executor.id)
                        Spacer()
                        Text(executor.tier.description)
                            .font(.caption.monospaced())
                            .foregroundStyle(executor.tier.isPixelDerived ? .orange : .secondary)
                    }
                }
            }

            Section("Application adapters") {
                ForEach(model.adapters) { adapter in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(adapter.id).fontWeight(.medium)
                        if let notes = adapter.capabilities.notes {
                            Text(notes).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(adapter.capabilities.supportedIntents.joined(separator: ", "))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }
}

struct LogViewer: View {
    @Environment(RobotViewModel.self) private var model
    @State private var minimumLevel: LogLevel = .debug
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Level", selection: $minimumLevel) {
                    Text("Trace").tag(LogLevel.trace)
                    Text("Debug").tag(LogLevel.debug)
                    Text("Info").tag(LogLevel.info)
                    Text("Warning").tag(LogLevel.warning)
                    Text("Error").tag(LogLevel.error)
                }
                .pickerStyle(.segmented)
                .frame(width: 340)

                TextField("Filter", text: $filter).textFieldStyle(.roundedBorder)
            }
            .padding(10)

            List(filtered, id: \.timestamp) { event in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(event.level.description)
                            .font(.caption2.bold().monospaced())
                            .foregroundStyle(color(for: event.level))
                        Text("[\(event.category)]")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        Text(event.message).font(.callout)
                    }
                    if !event.fields.isEmpty {
                        Text(event.fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "  "))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private var filtered: [LogEvent] {
        model.logs
            .filter { $0.level >= minimumLevel }
            .filter { filter.isEmpty || $0.formatted.localizedCaseInsensitiveContains(filter) }
            .suffix(300)
            .reversed()
    }

    private func color(for level: LogLevel) -> Color {
        switch level {
        case .error, .critical: return .red
        case .warning: return .orange
        case .notice: return .blue
        default: return .secondary
        }
    }
}

/// The confirmation a human sees before the robot does anything that could matter.
struct ApprovalSheet: View {
    @Environment(RobotViewModel.self) private var model
    let request: ApprovalRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: request.risk >= .high ? "exclamationmark.triangle.fill" : "questionmark.circle")
                    .font(.title)
                    .foregroundStyle(request.risk >= .high ? .red : .orange)
                VStack(alignment: .leading) {
                    Text("Approve this action?").font(.headline)
                    Text("Risk: \(request.risk.description)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("Action", value: request.intent.describedText)
                    if let target = request.resolvedTarget {
                        // The specific target is what makes this a real decision rather than a
                        // rubber stamp.
                        LabeledContent("Target", value: target)
                    }
                    if let context = request.context {
                        LabeledContent("Plan", value: context)
                    }
                    if let tier = request.tier {
                        LabeledContent("Method", value: tier.description)
                    }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Button("Deny") { model.resolveApproval(.denied(reason: "denied by the user")) }
                Spacer()
                Button("Allow for this session") { model.resolveApproval(.approvedForSession) }
                    .disabled(request.risk == .critical)
                Button("Allow once") { model.resolveApproval(.approved) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}
