import Foundation
import Testing
@testable import RobotKit

/// The JSON shapes a client in another language has to read and write.
///
/// Swift's synthesized `Codable` for an enum with associated values emits
/// `{"case":{"_0":value}}`, where `_0` is a compiler-generated label. Between two Swift programs
/// that is invisible; in a protocol a browser or editor bridge implements by hand it is a leak
/// of the compiler's internals into the contract. These tests pin the shapes so they cannot
/// regress to the synthesized form unnoticed.
@Suite("Wire encoding of domain enums")
struct WireCodingTests {
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private func json<T: Codable>(_ value: T) throws -> String {
        let text = String(data: try encoder.encode(WireBox(v: value)), encoding: .utf8) ?? ""
        return String(text.dropFirst(#"{"v":"#.count).dropLast())
    }

    private func decode<T: Codable>(_ type: T.Type, _ text: String) throws -> T {
        try decoder.decode(WireBox<T>.self, from: Data(#"{"v":\#(text)}"#.utf8)).v
    }

    // MARK: RiskLevel

    @Test("Risk levels travel as names, not as ordinals")
    func riskLevelShape() throws {
        // A client reading `"risk": 1` out of an approval prompt has to know Swift's case order
        // to show a person what they are being asked. The raw value orders the cases; it is not
        // the contract.
        #expect(try json(RiskLevel.low) == #""low""#)
        #expect(try json(RiskLevel.medium) == #""medium""#)
        #expect(try json(RiskLevel.high) == #""high""#)
        #expect(try json(RiskLevel.critical) == #""critical""#)
    }

    @Test("Risk levels round trip, and the older numeric form still decodes")
    func riskLevelRoundTrip() throws {
        for level in RiskLevel.allCases {
            #expect(try decode(RiskLevel.self, try json(level)) == level)
        }
        #expect(try decode(RiskLevel.self, "0") == .low)
        #expect(try decode(RiskLevel.self, "3") == .critical)
    }

    @Test("An unknown risk level is refused rather than defaulted")
    func riskLevelUnknownRefused() {
        // Defaulting would quietly turn a level this build does not know about into whatever the
        // default is — and the safe-looking default is the dangerous one.
        #expect(throws: (any Error).self) { try decode(RiskLevel.self, #""catastrophic""#) }
        #expect(throws: (any Error).self) { try decode(RiskLevel.self, "9") }
    }

    // MARK: ShellCommand

    @Test("A shell command needs only its executable")
    func shellCommandMinimalForm() throws {
        // Synthesized decoding would demand every field, defaults and all — the compiler's shape
        // leaking into what a hand-written client has to send.
        let command = try decode(ShellCommand.self, #"{"executable":"/usr/bin/true"}"#)
        #expect(command.executable == "/usr/bin/true")
        #expect(command.arguments.isEmpty)
        #expect(command.timeout == 120)
        #expect(!command.useShell)
    }

    // MARK: ObserveScope

    @Test("Observe scopes are strings or single-key objects")
    func observeScopeShape() throws {
        #expect(try json(ObserveScope.applicationsAndWindows) == #""applicationsAndWindows""#)
        #expect(try json(ObserveScope.frontmostWindow) == #""frontmostWindow""#)
        #expect(try json(ObserveScope.application(.bundleIdentifier("com.apple.Safari")))
            == #"{"application":{"bundleIdentifier":"com.apple.Safari"}}"#)
        #expect(try json(ObserveScope.applicationWindows(.bundleIdentifier("com.apple.Safari")))
            == #"{"applicationWindows":{"bundleIdentifier":"com.apple.Safari"}}"#)
    }

    @Test("Observe scopes round trip")
    func observeScopeRoundTrip() throws {
        let scopes: [ObserveScope] = [
            .applicationsAndWindows,
            .frontmostWindow,
            .application(.name("Safari")),
            .application(.frontmost),
            .applicationWindows(.name("Safari")),
            .applicationWindows(.frontmost),
            .window(WindowID(application: ApplicationID(bundleIdentifier: "com.x"), discriminator: "n1")),
        ]
        for scope in scopes {
            #expect(try decode(ObserveScope.self, try json(scope)) == scope, "\(scope) did not round trip")
        }
    }

    @Test("The legacy synthesized scope form still decodes")
    func observeScopeLegacy() throws {
        #expect(try decode(ObserveScope.self, #"{"applicationsAndWindows":{}}"#) == .applicationsAndWindows)
        #expect(try decode(ObserveScope.self, #"{"application":{"_0":{"name":{"_0":"Safari"}}}}"#)
            == .application(.name("Safari")))
    }

    @Test("An unknown scope is refused rather than silently defaulted")
    func observeScopeUnknownRefused() {
        // Defaulting would mean a typo in a client silently observed something other than what
        // was asked for.
        #expect(throws: (any Error).self) { _ = try decode(ObserveScope.self, #""everything""#) }
    }

    // MARK: ApplicationSelector

    @Test("Application selectors are strings or single-key objects")
    func applicationSelectorShape() throws {
        #expect(try json(ApplicationSelector.frontmost) == #""frontmost""#)
        #expect(try json(ApplicationSelector.bundleIdentifier("com.apple.Safari"))
            == #"{"bundleIdentifier":"com.apple.Safari"}"#)
        #expect(try json(ApplicationSelector.processIdentifier(4242)) == #"{"processIdentifier":4242}"#)
    }

    @Test("Application selectors round trip, legacy form included")
    func applicationSelectorRoundTrip() throws {
        let selectors: [ApplicationSelector] = [
            .frontmost, .name("Safari"), .bundleIdentifier("com.apple.Safari"),
            .path("/Applications/Safari.app"), .processIdentifier(99),
        ]
        for selector in selectors {
            #expect(try decode(ApplicationSelector.self, try json(selector)) == selector)
        }
        #expect(try decode(ApplicationSelector.self, #"{"name":{"_0":"Safari"}}"#) == .name("Safari"))
        #expect(try decode(ApplicationSelector.self, #"{"frontmost":{}}"#) == .frontmost)
    }

    // MARK: ElementValue

    @Test("An element value is the value itself")
    func elementValueShape() throws {
        // Wrapping it tells a reader nothing the JSON type does not already say.
        #expect(try json(ElementValue.string("Ada")) == #""Ada""#)
        #expect(try json(ElementValue.boolean(true)) == "true")
        #expect(try json(ElementValue.number(42)) == "42")
    }

    @Test("Element values round trip, and true is a boolean not a number")
    func elementValueRoundTrip() throws {
        #expect(try decode(ElementValue.self, #""Ada""#) == .string("Ada"))
        #expect(try decode(ElementValue.self, "true") == .boolean(true))
        #expect(try decode(ElementValue.self, "1") == .number(1))
        #expect(try decode(ElementValue.self, "2.5") == .number(2.5))
    }

    @Test("The legacy element value form still decodes")
    func elementValueLegacy() throws {
        #expect(try decode(ElementValue.self, #"{"string":{"_0":"Ada"}}"#) == .string("Ada"))
        #expect(try decode(ElementValue.self, #"{"boolean":{"_0":true}}"#) == .boolean(true))
    }

    // MARK: PerceptionSource

    @Test("Perception sources are the names they already print")
    func perceptionSourceShape() throws {
        // Provenance is on every node, so this is the most repeated shape in a snapshot.
        #expect(try json(PerceptionSource.accessibility) == #""accessibility""#)
        #expect(try json(PerceptionSource.adapter("editor")) == #""adapter:editor""#)
    }

    @Test("Perception sources round trip, legacy form included")
    func perceptionSourceRoundTrip() throws {
        let sources: [PerceptionSource] = [
            .accessibility, .workspace, .ocr, .vision, .dom, .process, .synthetic, .adapter("editor"),
        ]
        for source in sources {
            #expect(try decode(PerceptionSource.self, try json(source)) == source, "\(source) did not round trip")
        }
        #expect(try decode(PerceptionSource.self, #"{"accessibility":{}}"#) == .accessibility)
        #expect(try decode(PerceptionSource.self, #"{"adapter":{"_0":"editor"}}"#) == .adapter("editor"))
    }

    // MARK: The whole surface

    @Test("A state snapshot contains no compiler-generated field labels")
    func snapshotHasNoSynthesizedLabels() throws {
        // The blunt check: `_0` anywhere in a payload means a Swift enum's internals reached the
        // wire, and a bridge author would have to reverse-engineer it.
        var state = Fixtures.onboardingState()
        var element = state.elements[ElementID(rawValue: "name-field")]!
        element.value = .string("Ada")
        state.elements[element.id] = element

        let text = String(data: try encoder.encode(state), encoding: .utf8) ?? ""
        #expect(!text.contains("\"_0\""), "state snapshot leaks synthesized enum labels")
        #expect(text.contains(#""role":"button""#))
        #expect(text.contains(#""source":"accessibility""#))
    }

    @Test("A hand-written observe request decodes exactly as a bridge author would write it")
    func handWrittenRequestDecodes() throws {
        let scope = try decoder.decode(ObserveScope.self, from: Data(#""frontmostWindow""#.utf8))
        #expect(scope == .frontmostWindow)

        let scoped = try decoder.decode(
            ObserveScope.self,
            from: Data(#"{"application":{"bundleIdentifier":"com.microsoft.VSCode"}}"#.utf8)
        )
        #expect(scoped == .application(.bundleIdentifier("com.microsoft.VSCode")))
    }
}


/// Keeps every conversion at object depth, so a bare string or number payload cannot trip over
/// Foundation's varying top-level-fragment support.
private struct WireBox<V: Codable>: Codable {
    var v: V
}
