import Foundation
import Testing
@testable import RobotKit

/// What may and may not leave the machine.
///
/// The reasoning provider is the one destination from which a leak cannot be taken back. These
/// tests are about that boundary specifically: not "is the redactor correct" — that is
/// `SecretRedactionTests` — but "does everything outbound actually go through it".
@Suite("Nothing secret reaches the reasoning provider")
struct ReasoningRedactionTests {

    /// A provider that keeps the context it was handed, so a test can inspect exactly what would
    /// have been sent over the network.
    actor CapturingProvider: ReasoningProvider {
        nonisolated let identifier = "capture"
        nonisolated let modelDescription = "capture"
        private(set) var captured: ReasoningContext?

        func isAvailable() async -> Bool { true }

        func reason(about context: ReasoningContext) async throws -> ReasoningResponse {
            captured = context
            return ReasoningResponse(analysis: "noted")
        }
    }

    private func stateContainingSecret(_ secret: String) -> ComputerState {
        var state = ComputerState()
        let app = ApplicationID(bundleIdentifier: "com.example.App")
        let window = WindowID(application: app, discriminator: "w1")
        state.applications[app] = ApplicationNode(
            id: app, name: "App", bundleIdentifier: app.rawValue,
            processIdentifier: 1, isActive: true, windows: [window]
        )
        state.windows[window] = WindowNode(id: window, applicationID: app, title: "Settings", isFocused: true)
        state.frontmostApplication = app
        state.focusedWindow = window
        // A token pasted into a text field is the ordinary way this happens.
        let field = UIElementNode(
            id: ElementID(rawValue: "field"), role: .textField, rawRole: "AXTextField",
            label: "API key", value: .string(secret),
            actions: [ElementAction(name: "AXConfirm", kind: .confirm)],
            applicationID: app, windowID: window
        )
        state.elements[field.id] = field
        return state
    }

    @Test("A secret on screen does not reach the model")
    func stateSummaryIsRedacted() async throws {
        // An explicit redactor rather than the process registry: these suites run in parallel,
        // and a global that one test resets while another is reading it tests the scheduler.
        let secret = "figd_synthetic0123456789abcdef"
        let provider = CapturingProvider()
        let gateway = ReasoningGateway(
            provider: provider, finder: SemanticElementFinder(),
            redactor: SecretRedactor(literals: [secret])
        )
        _ = try await gateway.consult(
            goal: "read the key", state: stateContainingSecret(secret), attempts: [], events: []
        )

        let context = try #require(await provider.captured)
        #expect(!context.currentState.contains(secret))
        #expect(!context.currentState.contains("figd_"))
        // The element is still described — redaction removes the secret, not the context.
        #expect(context.currentState.contains("API key"))
    }

    @Test("A secret in a captured error does not reach the model")
    func errorsAreRedacted() async throws {
        let provider = CapturingProvider()
        let gateway = ReasoningGateway(
            provider: provider, finder: SemanticElementFinder(), redactor: SecretRedactor()
        )
        let failure = ActionResult(
            intentDescription: "run `deploy`",
            success: false,
            error: .processFailed(
                command: "deploy",
                exitCode: 1,
                stderr: "auth failed for Authorization: Bearer synthetic-token-abcdef123456"
            )
        )
        _ = try await gateway.consult(
            goal: "deploy", state: ComputerState(), attempts: [failure], events: []
        )

        let context = try #require(await provider.captured)
        let everything = context.errors.joined() + context.attempts.map { $0.error ?? "" }.joined()
        #expect(!everything.contains("synthetic-token"))
    }

    @Test("Notes supplied by a caller are redacted too")
    func notesAreRedacted() async throws {
        let provider = CapturingProvider()
        let gateway = ReasoningGateway(
            provider: provider, finder: SemanticElementFinder(), redactor: SecretRedactor()
        )
        _ = try await gateway.consult(
            goal: "help", state: ComputerState(), attempts: [], events: [],
            notes: ["last-response": #"{"api_key": "synthetic0123456789"}"#]
        )

        let context = try #require(await provider.captured)
        #expect(!context.notes.values.joined().contains("synthetic0123456789"))
    }

    @Test("The environment is not part of the context at all")
    func environmentIsNeverIncluded() async throws {
        // Not "is it redacted" — it must not be there in the first place. If a future change
        // starts including the environment, one of these names will appear.
        //
        // Read rather than written: `setenv` races every concurrent reader of `environ` in the
        // process, and that race is a segfault.
        let environment = ProcessInfo.processInfo.environment
        let provider = CapturingProvider()
        let gateway = ReasoningGateway(provider: provider, finder: SemanticElementFinder())
        _ = try await gateway.consult(
            goal: "do something", state: ComputerState(), attempts: [], events: []
        )

        let context = try #require(await provider.captured)
        let encoded = String(decoding: try JSONEncoder().encode(context), as: UTF8.self)
        for name in environment.keys where name.count > 3 {
            #expect(!encoded.contains(name), "the environment variable \(name) reached the model")
        }
    }
}

/// The other end of the same question: what gets written down.
@Suite("Nothing secret reaches the log")
struct LogRedactionTests {

    final class CollectingSink: LogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var records: [LogEvent] = []

        func write(_ event: LogEvent) {
            lock.lock(); defer { lock.unlock() }
            records.append(event)
        }
        var events: [LogEvent] {
            lock.lock(); defer { lock.unlock() }
            return records
        }
    }

    @Test("A registered secret is removed from the message and from every field")
    func loggedSecretsAreRedacted() {
        let secret = "synthetic-log-secret-77213"
        let sink = CollectingSink()
        let logger = RobotLogger(
            minimumLevel: .trace, sinks: [sink], redactor: SecretRedactor(literals: [secret])
        )
        logger.info("test", "sending \(secret) upstream", ["header": "Bearer \(secret)", "app": "Notes"])

        let event = sink.events[0]
        #expect(!event.message.contains(secret))
        #expect(!event.fields["header"]!.contains(secret))
        #expect(event.fields["app"] == "Notes", "ordinary fields must survive untouched")
    }

    @Test("A field named like a credential is blanked whatever it holds")
    func credentialFieldsAreBlanked() {
        let sink = CollectingSink()
        let logger = RobotLogger(minimumLevel: .trace, sinks: [sink], redactor: SecretRedactor())
        logger.info("test", "authenticating", ["api_key": "anything-at-all", "user": "someone"])

        #expect(sink.events[0].fields["api_key"] == SecretRedactor.placeholder)
        #expect(sink.events[0].fields["user"] == "someone")
    }
}
